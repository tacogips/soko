use std::process::Command;

fn run(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_soko-client"))
        .env_remove("SOKO_ENDPOINT")
        .env_remove("AWS_ENDPOINT_URL")
        .args(["--endpoint", "http://localhost:9000"])
        .args(args)
        .output()
        .unwrap()
}

#[test]
fn invalid_object_and_path_traversal_are_usage_errors() {
    assert_eq!(run(&["get", "bare"]).status.code(), Some(2));
    assert_eq!(run(&["get", "s3://bucket/../evil"]).status.code(), Some(2));
    assert_eq!(
        run(&["get", "s3://bucket/a/../../evil"]).status.code(),
        Some(2)
    );
}

#[test]
fn presigned_expiry_limits_are_usage_errors() {
    assert_eq!(
        run(&["presign", "s3://bucket/key", "--expires", "0"])
            .status
            .code(),
        Some(2)
    );
    assert_eq!(
        run(&["presign", "s3://bucket/key", "--expires", "604801"])
            .status
            .code(),
        Some(2)
    );
}

#[test]
fn valid_presign_includes_requested_expiry() {
    let output = Command::new(env!("CARGO_BIN_EXE_soko-client"))
        .env("SOKO_ACCESS_KEY_ID", "test-key")
        .env("SOKO_SECRET_ACCESS_KEY", "test-secret")
        .env_remove("AWS_SESSION_TOKEN")
        .args([
            "--endpoint",
            "http://localhost:9000",
            "presign",
            "s3://bucket/key",
            "--expires",
            "3600",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert!(
        String::from_utf8(output.stdout)
            .unwrap()
            .contains("X-Amz-Expires=3600")
    );
}

#[test]
fn head_status_maps_to_documented_exit_codes() {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    for (status, expected, fail_304) in [
        (403, 3, false),
        (404, 4, false),
        (412, 5, false),
        (416, 5, false),
        (304, 0, false),
        (304, 6, true),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            let mut request = [0; 4096];
            let _ = socket.read(&mut request).unwrap();
            write!(
                socket,
                "HTTP/1.1 {status} Test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            )
            .unwrap();
        });
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_soko-client"));
        cmd.args([
            "--endpoint",
            &format!("http://{address}"),
            "--max-retries",
            "0",
        ]);
        if fail_304 {
            cmd.arg("--fail-on-304");
        }
        let output = cmd.args(["head", "s3://bucket/key"]).output().unwrap();
        server.join().unwrap();
        assert_eq!(output.status.code(), Some(expected), "status {status}");
    }
}

fn run_with_mock(args: &[&str], expected_requests: usize) -> (std::process::Output, Vec<String>) {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::time::{Duration, Instant};
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut requests = Vec::new();
        while requests.len() < expected_requests && Instant::now() < deadline {
            let (mut socket, _) = match listener.accept() {
                Ok(value) => value,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(5));
                    continue;
                }
                Err(error) => panic!("accept failed: {error}"),
            };
            socket.set_nonblocking(false).unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut bytes = Vec::new();
            let mut buf = [0; 4096];
            while !bytes.windows(4).any(|part| part == b"\r\n\r\n") {
                let len = socket.read(&mut buf).unwrap();
                if len == 0 {
                    break;
                }
                bytes.extend_from_slice(&buf[..len]);
            }
            let request = String::from_utf8_lossy(&bytes).into_owned();
            let first = request.lines().next().unwrap_or("");
            let is_head = first.starts_with("HEAD ");
            let is_get = first.starts_with("GET ");
            let is_listing = first.starts_with("GET / HTTP/");
            let ranged = request.to_ascii_lowercase().contains("range: bytes=0-3");
            let payload: &[u8] = if is_listing {
                b"<ListAllMyBucketsResult><Buckets><Bucket><Name>bucket</Name><CreationDate>2020</CreationDate></Bucket></Buckets></ListAllMyBucketsResult>".as_slice()
            } else if is_get {
                b"data"
            } else {
                b""
            };
            let status = if ranged {
                "206 Partial Content"
            } else {
                "200 OK"
            };
            let length = if is_head { 4 } else { payload.len() };
            let content_range = if ranged {
                "Content-Range: bytes 0-3/4\r\n"
            } else {
                ""
            };
            write!(socket, "HTTP/1.1 {status}\r\nContent-Length: {length}\r\nETag: \"abc\"\r\n{content_range}Connection: close\r\n\r\n").unwrap();
            if !is_head {
                socket.write_all(payload).unwrap();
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
    assert_eq!(
        requests.len(),
        expected_requests,
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    (output, requests)
}

#[test]
fn cli_object_commands_exchange_expected_data() {
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("download");
    let dest = dest.to_str().unwrap();
    let (_, requests) = run_with_mock(&["get", "s3://bucket/key", dest], 2);
    assert!(requests[0].starts_with("HEAD /bucket/key "));
    assert!(requests[1].starts_with("GET /bucket/key "));
    assert_eq!(std::fs::read(dest).unwrap(), b"data");
    let (output, _) = run_with_mock(&["cat", "s3://bucket/key"], 1);
    assert_eq!(output.stdout, b"data");
    let (output, _) = run_with_mock(&["head", "s3://bucket/key"], 1);
    assert!(
        String::from_utf8(output.stdout)
            .unwrap()
            .contains("etag: \"abc\"")
    );
    let src = dir.path().join("upload");
    std::fs::write(&src, b"data").unwrap();
    let (_, requests) = run_with_mock(&["put", src.to_str().unwrap(), "s3://bucket/key"], 1);
    assert!(requests[0].starts_with("PUT /bucket/key "));
    let (_, requests) = run_with_mock(&["rm", "s3://bucket/key"], 1);
    assert!(requests[0].starts_with("DELETE /bucket/key "));
}

#[test]
fn cli_bucket_commands_and_benchmark_work() {
    let (output, _) = run_with_mock(&["ls"], 1);
    assert!(String::from_utf8(output.stdout).unwrap().contains("bucket"));
    let (_, requests) = run_with_mock(&["mb", "bucket"], 1);
    assert!(requests[0].starts_with("PUT /bucket "));
    let (_, requests) = run_with_mock(&["rb", "bucket"], 1);
    assert!(requests[0].starts_with("DELETE /bucket "));
    let (output, requests) =
        run_with_mock(&["bench-read", "s3://bucket/key", "--iterations", "1"], 2);
    assert!(
        requests[1]
            .to_ascii_lowercase()
            .contains("range: bytes=0-3")
    );
    assert!(String::from_utf8(output.stdout).unwrap().contains("MB/s"));
}
