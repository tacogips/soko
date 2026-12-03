use soko_client::bench::{percentile_ms, plan_range_offsets};
use std::{
    collections::HashSet,
    io::{Read, Write},
    net::TcpListener,
    process::{Command, Output},
    time::{Duration, Instant},
};

fn run_cli_no_server(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_soko-client"))
        .env_remove("SOKO_ENDPOINT")
        .env_remove("AWS_ENDPOINT_URL")
        .env_remove("SOKO_ACCESS_KEY_ID")
        .env_remove("SOKO_SECRET_ACCESS_KEY")
        .env_remove("AWS_ACCESS_KEY_ID")
        .env_remove("AWS_SECRET_ACCESS_KEY")
        .args(["--endpoint", "http://127.0.0.1:1"])
        .args(args)
        .output()
        .unwrap()
}

fn parse_range_header_line(request: &str) -> Option<(usize, usize)> {
    for line in request.lines() {
        let lower = line.to_ascii_lowercase();
        if let Some(rest) = lower.strip_prefix("range:") {
            let value = rest.trim();
            if let Some(spec) = value.strip_prefix("bytes=")
                && let Some((first, last)) = spec.split_once('-')
            {
                let first = first.trim().parse::<usize>().ok()?;
                let last = last.trim().parse::<usize>().ok()?;
                return Some((first, last));
            }
        }
    }
    None
}

fn run_with_object_server(
    payload: Vec<u8>,
    args: &[&str],
    expected_requests: usize,
) -> (Output, Vec<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut requests = Vec::new();
        while requests.len() < expected_requests && Instant::now() < deadline {
            let (mut socket, _) = match listener.accept() {
                Ok(value) => value,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(2));
                    continue;
                }
                Err(error) => panic!("accept failed: {error}"),
            };
            socket.set_nonblocking(false).unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut bytes = Vec::new();
            let mut buf = [0_u8; 4096];
            while !bytes.windows(4).any(|part| part == b"\r\n\r\n") {
                let len = socket.read(&mut buf).unwrap();
                if len == 0 {
                    break;
                }
                bytes.extend_from_slice(&buf[..len]);
            }
            let request = String::from_utf8_lossy(&bytes).into_owned();
            let first_line = request.lines().next().unwrap_or("");
            let is_head = first_line.starts_with("HEAD ");
            let total = payload.len();
            if is_head {
                write!(
                    socket,
                    "HTTP/1.1 200 OK\r\nContent-Length: {total}\r\nETag: \"bench-etag\"\r\nConnection: close\r\n\r\n"
                )
                .unwrap();
            } else if let Some((first, last)) = parse_range_header_line(&request) {
                let slice = &payload[first..=last];
                write!(
                    socket,
                    "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {first}-{last}/{total}\r\nETag: \"bench-etag\"\r\nConnection: close\r\n\r\n",
                    slice.len()
                )
                .unwrap();
                socket.write_all(slice).unwrap();
            } else {
                write!(
                    socket,
                    "HTTP/1.1 200 OK\r\nContent-Length: {total}\r\nETag: \"bench-etag\"\r\nConnection: close\r\n\r\n"
                )
                .unwrap();
                socket.write_all(&payload).unwrap();
            }
            requests.push(request);
        }
        requests
    });

    let output = Command::new(env!("CARGO_BIN_EXE_soko-client"))
        .env_remove("SOKO_ACCESS_KEY_ID")
        .env_remove("SOKO_SECRET_ACCESS_KEY")
        .env_remove("AWS_ACCESS_KEY_ID")
        .env_remove("AWS_SECRET_ACCESS_KEY")
        .args([
            "--endpoint",
            &format!("http://{address}"),
            "--max-retries",
            "0",
        ])
        .args(args)
        .output()
        .unwrap();
    let requests = server.join().unwrap();
    (output, requests)
}

fn assert_finite_number(value: &serde_json::Value, field: &str) -> f64 {
    let number = value
        .get(field)
        .and_then(serde_json::Value::as_f64)
        .unwrap_or_else(|| panic!("field `{field}` must be a finite JSON number: {value}"));
    assert!(
        number.is_finite() && number >= 0.0,
        "field `{field}` must be finite and non-negative, got {number}"
    );
    number
}

#[test]
fn percentile_ms_is_monotonic_across_sample_sizes() {
    for count in [1_usize, 2, 10, 100] {
        let samples: Vec<f64> = (1..=count).map(|i| (i as f64) * 0.001).collect();
        let p50 = percentile_ms(&samples, 50);
        let p95 = percentile_ms(&samples, 95);
        let p99 = percentile_ms(&samples, 99);
        assert!(p50.is_finite() && p95.is_finite() && p99.is_finite());
        assert!(
            p50 <= p95 && p95 <= p99,
            "expected p50 ({p50}) <= p95 ({p95}) <= p99 ({p99}) for count={count}"
        );
    }
    assert_eq!(percentile_ms(&[], 50), 0.0);
}

#[test]
fn plan_range_offsets_stays_in_bounds_and_covers_distinct_offsets() {
    let size = 100;
    let chunk_size = 16;
    let offsets = plan_range_offsets(size, chunk_size, 7);
    assert_eq!(offsets.len(), 7);
    let mut starts = HashSet::new();
    for &(first, last) in &offsets {
        assert!(first <= last, "expected first ({first}) <= last ({last})");
        assert!(last < size, "expected last ({last}) < size ({size})");
        assert!(last - first < chunk_size);
        starts.insert(first);
    }
    assert_eq!(
        starts.len(),
        7,
        "expected 7 distinct chunk offsets for size={size}, chunk_size={chunk_size}"
    );

    let clamped = plan_range_offsets(10, 64, 3);
    assert_eq!(clamped, vec![(0, 9), (0, 9), (0, 9)]);
    assert!(plan_range_offsets(0, 16, 4).is_empty());
    assert!(plan_range_offsets(64, 0, 4).is_empty());
    assert!(plan_range_offsets(64, 16, 0).is_empty());
}

#[test]
fn bench_read_sequential_profile_json_schema() {
    let payload: Vec<u8> = (0..64_u8).collect();
    let (output, requests) = run_with_object_server(
        payload,
        &[
            "--json",
            "bench-read",
            "s3://bucket/key",
            "--profile",
            "sequential",
            "--iterations",
            "3",
        ],
        4,
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(requests.len(), 4);
    assert!(requests[0].starts_with("HEAD /bucket/key "));
    for req in &requests[1..] {
        let lower = req.to_ascii_lowercase();
        assert!(lower.contains("range: bytes=0-63"));
        assert!(lower.contains("if-match: \"bench-etag\""));
    }

    let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(json["profile"], "sequential");
    assert_eq!(json["iterations"], 3);
    assert_eq!(json["bytes_transferred"], 192);
    assert_finite_number(&json, "elapsed_ms");
    assert_finite_number(&json, "throughput_mb_s");
    assert_finite_number(&json, "ops_per_sec");
    let p50 = assert_finite_number(&json, "p50_ms");
    let p95 = assert_finite_number(&json, "p95_ms");
    let p99 = assert_finite_number(&json, "p99_ms");
    assert!(p50 <= p95 && p95 <= p99);
}

#[test]
fn bench_read_range_profile_executes_distinct_if_match_ranges() {
    let payload: Vec<u8> = (0..64_u8).collect();
    let (output, requests) = run_with_object_server(
        payload,
        &[
            "--json",
            "--chunk-size",
            "16",
            "bench-read",
            "s3://bucket/key",
            "--profile",
            "range",
            "--iterations",
            "4",
        ],
        5,
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(requests.len(), 5);
    assert!(requests[0].starts_with("HEAD /bucket/key "));

    let mut seen_ranges = HashSet::new();
    for req in &requests[1..] {
        let lower = req.to_ascii_lowercase();
        assert!(req.starts_with("GET /bucket/key "));
        assert!(lower.contains("if-match: \"bench-etag\""));
        let range = parse_range_header_line(req).expect("range header present");
        assert_eq!(range.1 - range.0 + 1, 16);
        seen_ranges.insert(range);
    }
    assert_eq!(seen_ranges.len(), 4);

    let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(json["profile"], "range");
    assert_eq!(json["iterations"], 4);
    assert_eq!(json["bytes_transferred"], 64);
    assert_finite_number(&json, "elapsed_ms");
    assert_finite_number(&json, "throughput_mb_s");
    assert_finite_number(&json, "ops_per_sec");
    let p50 = assert_finite_number(&json, "p50_ms");
    let p95 = assert_finite_number(&json, "p95_ms");
    let p99 = assert_finite_number(&json, "p99_ms");
    assert!(p50 <= p95 && p95 <= p99);
}

#[test]
fn bench_read_tail_profile_json_and_text_output() {
    let payload: Vec<u8> = (0..100_u8).collect();
    let (output, requests) = run_with_object_server(
        payload.clone(),
        &[
            "--json",
            "bench-read",
            "s3://bucket/key",
            "--profile",
            "tail",
            "--tail-bytes",
            "16",
            "--iterations",
            "5",
        ],
        6,
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(requests.len(), 6);
    assert!(requests[0].starts_with("HEAD /bucket/key "));
    for req in &requests[1..] {
        let lower = req.to_ascii_lowercase();
        assert!(lower.contains("range: bytes=84-99"));
        assert!(lower.contains("if-match: \"bench-etag\""));
    }

    let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(json["profile"], "tail");
    assert_eq!(json["iterations"], 5);
    assert_eq!(json["bytes_transferred"], 80);
    assert_finite_number(&json, "elapsed_ms");
    assert_finite_number(&json, "throughput_mb_s");
    assert_finite_number(&json, "ops_per_sec");
    assert_finite_number(&json, "p50_ms");
    assert_finite_number(&json, "p95_ms");
    assert_finite_number(&json, "p99_ms");

    let (text_output, _) = run_with_object_server(
        payload,
        &[
            "bench-read",
            "s3://bucket/key",
            "--profile",
            "tail",
            "--tail-bytes",
            "16",
            "--iterations",
            "5",
        ],
        6,
    );
    assert_eq!(text_output.status.code(), Some(0));
    let text = String::from_utf8(text_output.stdout).unwrap();
    assert!(text.contains("profile=tail"), "text: {text}");
    assert!(text.contains("MB/s"), "text: {text}");
    assert!(text.contains("ops/s"), "text: {text}");
    assert!(text.contains("p50="), "text: {text}");
    assert!(text.contains("p95="), "text: {text}");
    assert!(text.contains("p99="), "text: {text}");
}

#[test]
fn bench_read_tail_clamps_to_object_size() {
    let payload: Vec<u8> = (0..12_u8).collect();
    let (output, requests) = run_with_object_server(
        payload,
        &[
            "--json",
            "bench-read",
            "s3://bucket/key",
            "--profile",
            "tail",
            "--tail-bytes",
            "1024",
            "--iterations",
            "2",
        ],
        3,
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(requests.len(), 3);
    for req in &requests[1..] {
        assert!(req.to_ascii_lowercase().contains("range: bytes=0-11"));
    }
    let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(json["bytes_transferred"], 24);
}

#[test]
fn bench_read_validation_errors_return_exit_code_2() {
    assert_eq!(
        run_cli_no_server(&["bench-read", "s3://bucket/key", "--iterations", "0"])
            .status
            .code(),
        Some(2)
    );
    assert_eq!(
        run_cli_no_server(&["bench-read", "s3://bucket/key", "--tail-bytes", "0"])
            .status
            .code(),
        Some(2)
    );
    assert_eq!(
        run_cli_no_server(&["bench-read", "s3://bucket/key", "--profile", "invalid"])
            .status
            .code(),
        Some(2)
    );
    assert_eq!(
        run_cli_no_server(&[
            "--range",
            "bytes=0-3",
            "bench-read",
            "s3://bucket/key",
            "--profile",
            "tail",
        ])
        .status
        .code(),
        Some(2)
    );
}

#[test]
fn bench_read_empty_object_rejects_range_and_tail_with_exit_code_5() {
    for profile in ["range", "tail"] {
        let (output, requests) = run_with_object_server(
            Vec::new(),
            &[
                "bench-read",
                "s3://bucket/key",
                "--profile",
                profile,
                "--iterations",
                "1",
            ],
            1,
        );
        assert_eq!(requests.len(), 1);
        assert_eq!(
            output.status.code(),
            Some(5),
            "profile={profile}, stderr={}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}
