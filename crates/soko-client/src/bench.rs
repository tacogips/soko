//! Read benchmark profiles and latency/throughput reporting.
use crate::{SokoClient, transport::ClientError};
use bytes::Bytes;
use soko_s3_core::{
    range::{RangeSpec, ResolvedRange, resolve_range},
    range_plan::ChunkExpectation,
    types::{BucketName, ETag, ObjectKey, S3Error, S3Op},
};
use std::{fmt, time::Instant};
use tokio::task::JoinSet;

/// Workload profile for `soko-client bench-read`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum BenchProfile {
    #[default]
    Sequential,
    Range,
    Tail,
}

impl fmt::Display for BenchProfile {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Sequential => f.write_str("sequential"),
            Self::Range => f.write_str("range"),
            Self::Tail => f.write_str("tail"),
        }
    }
}

/// Configuration for executing a read benchmark.
#[derive(Debug, Clone)]
pub struct BenchConfig {
    pub profile: BenchProfile,
    pub iterations: u32,
    pub range: Option<RangeSpec>,
    pub chunk_size: u64,
    pub concurrency: usize,
    pub tail_bytes: u64,
}

/// Aggregated throughput and latency report for a read benchmark run.
#[derive(Debug, Clone, serde::Serialize)]
pub struct BenchReport {
    pub profile: BenchProfile,
    pub iterations: u32,
    pub bytes_transferred: u64,
    pub elapsed_ms: f64,
    pub throughput_mb_s: f64,
    pub ops_per_sec: f64,
    pub p50_ms: f64,
    pub p95_ms: f64,
    pub p99_ms: f64,
}

/// Format a [`BenchReport`] as a single human-readable summary line.
#[must_use]
pub fn format_bench_text(report: &BenchReport) -> String {
    format!(
        "profile={} {:.2} MB/s {:.2} ops/s p50={:.2}ms p95={:.2}ms p99={:.2}ms",
        report.profile,
        report.throughput_mb_s,
        report.ops_per_sec,
        report.p50_ms,
        report.p95_ms,
        report.p99_ms,
    )
}

/// Compute the requested percentile in milliseconds from a sorted slice of durations in seconds.
#[must_use]
pub fn percentile_ms(sorted_secs: &[f64], percentile: usize) -> f64 {
    if sorted_secs.is_empty() {
        return 0.0;
    }
    let idx = (sorted_secs.len() - 1).saturating_mul(percentile.min(100)) / 100;
    sorted_secs[idx] * 1000.0
}

fn gcd(mut a: u64, mut b: u64) -> u64 {
    while b != 0 {
        let rem = a % b;
        a = b;
        b = rem;
    }
    a
}

/// Deterministically plan inclusive `(first, last)` byte intervals within `[0, size)`.
///
/// Uses a golden-ratio coprime stride over available chunks so consecutive operations exercise
/// distinct offsets across the object rather than repeating offset `0`.
#[must_use]
pub fn plan_range_offsets(size: u64, chunk_size: u64, iterations: u32) -> Vec<(u64, u64)> {
    if size == 0 || chunk_size == 0 || iterations == 0 {
        return Vec::new();
    }
    let span = chunk_size.min(size);
    let num_chunks = size.div_ceil(span);
    if num_chunks == 1 {
        return vec![(0, size - 1); iterations as usize];
    }
    let mut step = ((num_chunks as f64) * 0.618_033_988_749_894_9)
        .round()
        .clamp(1.0, (num_chunks - 1) as f64) as u64;
    while gcd(step, num_chunks) != 1 {
        step += 1;
        if step >= num_chunks {
            step = 1;
        }
    }
    let mut intervals = Vec::with_capacity(iterations as usize);
    for i in 0..iterations {
        let chunk_idx = ((u128::from(i) * u128::from(step)) % u128::from(num_chunks)) as u64;
        let first = chunk_idx * span;
        let last = first.saturating_add(span - 1).min(size - 1);
        intervals.push((first, last));
    }
    intervals
}

fn invalid_range_error() -> ClientError {
    ClientError::S3(S3Error {
        status: 416,
        code: "InvalidRange".into(),
        message: "range is unsatisfiable".into(),
        resource: None,
        request_id: None,
    })
}

#[derive(Clone)]
struct PinnedObject {
    client: SokoClient,
    bucket: BucketName,
    key: ObjectKey,
    etag: ETag,
    size: u64,
}

async fn fetch_validated_range(
    target: &PinnedObject,
    first: u64,
    last: u64,
) -> Result<u64, ClientError> {
    let headers = vec![
        ("range".into(), format!("bytes={first}-{last}")),
        ("if-match".into(), target.etag.to_string()),
    ];
    let response = target
        .client
        .request(
            S3Op::GetObject,
            http::Method::GET,
            Some(&target.bucket),
            Some(&target.key),
            "",
            headers,
            Bytes::new(),
        )
        .await?;
    let expectation = ChunkExpectation {
        first,
        last,
        total_size: target.size,
        etag: target.etag.clone(),
    };
    let body = crate::transport::read_validated_range_body(response, &expectation).await?;
    Ok(body.len() as u64)
}

async fn run_sequential_iteration(
    target: &PinnedObject,
    resolved: ResolvedRange,
    chunk_size: u64,
    concurrency: usize,
) -> Result<u64, ClientError> {
    let mut next = Some(resolved.first);
    let mut workers = JoinSet::new();
    let mut total = 0_u64;
    loop {
        while workers.len() < concurrency {
            let Some(first) = next else { break };
            let last = first.saturating_add(chunk_size - 1).min(resolved.last);
            next = if last == resolved.last {
                None
            } else {
                Some(last + 1)
            };
            let target = target.clone();
            workers.spawn(async move { fetch_validated_range(&target, first, last).await });
        }
        match workers.join_next().await {
            Some(Ok(Ok(len))) => {
                total = total.checked_add(len).ok_or_else(|| {
                    ClientError::ChunkValidation("benchmark size overflow".into())
                })?;
            }
            Some(Ok(Err(error))) => {
                workers.abort_all();
                while workers.join_next().await.is_some() {}
                return Err(error);
            }
            Some(Err(error)) => {
                workers.abort_all();
                while workers.join_next().await.is_some() {}
                return Err(ClientError::Transport(error.to_string()));
            }
            None => break,
        }
    }
    Ok(total)
}

async fn run_concurrent_ranges(
    target: &PinnedObject,
    intervals: Vec<(u64, u64)>,
    concurrency: usize,
) -> Result<(u64, Vec<f64>), ClientError> {
    let mut iter = intervals.into_iter();
    let mut workers = JoinSet::new();
    let mut total = 0_u64;
    let mut samples = Vec::new();
    loop {
        while workers.len() < concurrency {
            let Some((first, last)) = iter.next() else {
                break;
            };
            let target = target.clone();
            workers.spawn(async move {
                let start = Instant::now();
                let len = fetch_validated_range(&target, first, last).await?;
                Ok::<(u64, f64), ClientError>((len, start.elapsed().as_secs_f64()))
            });
        }
        match workers.join_next().await {
            Some(Ok(Ok((len, secs)))) => {
                total = total.checked_add(len).ok_or_else(|| {
                    ClientError::ChunkValidation("benchmark size overflow".into())
                })?;
                samples.push(secs);
            }
            Some(Ok(Err(error))) => {
                workers.abort_all();
                while workers.join_next().await.is_some() {}
                return Err(error);
            }
            Some(Err(error)) => {
                workers.abort_all();
                while workers.join_next().await.is_some() {}
                return Err(ClientError::Transport(error.to_string()));
            }
            None => break,
        }
    }
    Ok((total, samples))
}

/// Run a read benchmark against `bucket/key` using the requested workload profile.
pub async fn run_bench_read(
    client: &SokoClient,
    bucket: &BucketName,
    key: &ObjectKey,
    cfg: &BenchConfig,
) -> Result<BenchReport, ClientError> {
    if cfg.iterations == 0 {
        return Err(ClientError::ChunkValidation(
            "iterations must be positive".into(),
        ));
    }
    if cfg.chunk_size == 0 {
        return Err(ClientError::ChunkValidation(
            "chunk size must be positive".into(),
        ));
    }
    if cfg.concurrency == 0 {
        return Err(ClientError::ChunkValidation(
            "concurrency must be positive".into(),
        ));
    }
    if cfg.profile == BenchProfile::Tail && cfg.range.is_some() {
        return Err(ClientError::InvalidInput(
            "tail profile cannot be combined with a range".into(),
        ));
    }
    if cfg.profile == BenchProfile::Tail && cfg.tail_bytes == 0 {
        return Err(ClientError::ChunkValidation(
            "tail bytes must be positive".into(),
        ));
    }

    let meta = client.head_object(bucket, key).await?;
    let size = meta
        .content_length
        .ok_or_else(|| ClientError::ChunkValidation("missing content length".into()))?;
    let etag = meta
        .etag
        .filter(|v| !v.weak)
        .ok_or_else(|| ClientError::ChunkValidation("missing strong ETag".into()))?;
    let target = PinnedObject {
        client: client.clone(),
        bucket: bucket.clone(),
        key: key.clone(),
        etag,
        size,
    };

    let (wall_start, bytes_transferred, mut samples) = match cfg.profile {
        BenchProfile::Sequential => {
            if size == 0 && cfg.range.is_none() {
                let wall_start = Instant::now();
                let mut total = 0_u64;
                let mut samples = Vec::with_capacity(cfg.iterations as usize);
                for _ in 0..cfg.iterations {
                    let start = Instant::now();
                    let (head, response) = client
                        .get_object_stream_with_options(
                            bucket,
                            key,
                            &crate::client::GetObjectStreamOptions {
                                if_match: Some(target.etag.to_string()),
                                ..Default::default()
                            },
                        )
                        .await?;
                    let tags: Vec<_> = head
                        .headers
                        .iter()
                        .filter(|(name, _)| name.eq_ignore_ascii_case("etag"))
                        .collect();
                    if head.status != 200
                        || tags.len() != 1
                        || !soko_s3_core::types::ETag::parse(&tags[0].1)
                            .is_ok_and(|tag| tag.strong_eq(&target.etag))
                    {
                        return Err(ClientError::ChunkValidation(
                            "invalid zero-byte response ETag".into(),
                        ));
                    }
                    let body = response.bytes().await?.1;
                    if !body.is_empty() {
                        return Err(ClientError::ChunkValidation(
                            "invalid zero-byte response length".into(),
                        ));
                    }
                    total = total.checked_add(body.len() as u64).ok_or_else(|| {
                        ClientError::ChunkValidation("benchmark size overflow".into())
                    })?;
                    samples.push(start.elapsed().as_secs_f64());
                }
                (wall_start, total, samples)
            } else {
                let resolved = match cfg.range {
                    Some(spec) => resolve_range(spec, size),
                    None => size
                        .checked_sub(1)
                        .map(|last| ResolvedRange { first: 0, last }),
                }
                .ok_or_else(invalid_range_error)?;
                let wall_start = Instant::now();
                let mut total = 0_u64;
                let mut samples = Vec::with_capacity(cfg.iterations as usize);
                for _ in 0..cfg.iterations {
                    let start = Instant::now();
                    let len = run_sequential_iteration(
                        &target,
                        resolved,
                        cfg.chunk_size,
                        cfg.concurrency,
                    )
                    .await?;
                    total = total.checked_add(len).ok_or_else(|| {
                        ClientError::ChunkValidation("benchmark size overflow".into())
                    })?;
                    samples.push(start.elapsed().as_secs_f64());
                }
                (wall_start, total, samples)
            }
        }
        BenchProfile::Range => {
            if size == 0 {
                return Err(invalid_range_error());
            }
            let intervals = match cfg.range {
                Some(spec) => {
                    let resolved = resolve_range(spec, size).ok_or_else(invalid_range_error)?;
                    vec![(resolved.first, resolved.last); cfg.iterations as usize]
                }
                None => plan_range_offsets(size, cfg.chunk_size, cfg.iterations),
            };
            let wall_start = Instant::now();
            let (total, samples) =
                run_concurrent_ranges(&target, intervals, cfg.concurrency).await?;
            (wall_start, total, samples)
        }
        BenchProfile::Tail => {
            if size == 0 {
                return Err(invalid_range_error());
            }
            let effective_tail = cfg.tail_bytes.min(size);
            let first = size - effective_tail;
            let last = size - 1;
            let intervals = vec![(first, last); cfg.iterations as usize];
            let wall_start = Instant::now();
            let (total, samples) =
                run_concurrent_ranges(&target, intervals, cfg.concurrency).await?;
            (wall_start, total, samples)
        }
    };

    let elapsed_secs = wall_start.elapsed().as_secs_f64().max(1e-9);
    samples.sort_by(f64::total_cmp);
    Ok(BenchReport {
        profile: cfg.profile,
        iterations: cfg.iterations,
        bytes_transferred,
        elapsed_ms: elapsed_secs * 1000.0,
        throughput_mb_s: bytes_transferred as f64 / 1_000_000.0 / elapsed_secs,
        ops_per_sec: f64::from(cfg.iterations) / elapsed_secs,
        p50_ms: percentile_ms(&samples, 50),
        p95_ms: percentile_ms(&samples, 95),
        p99_ms: percentile_ms(&samples, 99),
    })
}
