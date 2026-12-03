use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::fd::AsFd;
use std::sync::{Arc, atomic::AtomicBool};
use std::thread;
use std::time::{Duration, Instant};

use soko_server::sendfile::{
    PrefixedIo, RawParseOutcome, SendControl, SendOutcome, sendfile_response_blocking,
    try_parse_eligible_request, write_all_raw_response, write_all_raw_response_with_control,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const LIMIT: usize = 65536;

#[test]
fn framing_gate_accepts_only_body_free_methods_and_preserves_boundaries() {
    for request in [
        "GET /bucket/key HTTP/1.1\r\nHost: example\r\n\r\n",
        "HEAD /bucket/key HTTP/1.1\r\nHost: example\r\nContent-Length: 0\r\n\r\n",
    ] {
        assert!(matches!(
            try_parse_eligible_request(request.as_bytes(), LIMIT),
            RawParseOutcome::Eligible { .. }
        ));
    }
    for request in [
        "GET /b/k HTTP/1.1\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nHost: example\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nHost: other\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example:99999\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: \r\n\r\n",
        "HEAD /bucket/key HTTP/1.1\r\nHost: example\r\nContent-Length: 5\r\n\r\nabcdeGET /b/k HTTP/1.1\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nContent-Length: 10\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nContent-Length: +0\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nContent-Length: 0, 0\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nExpect: 100-continue\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\nUpgrade: websocket\r\n\r\n",
        "PUT /b/k HTTP/1.1\r\nHost: example\r\n\r\n",
        "POST /b/k HTTP/1.1\r\nHost: example\r\n\r\n",
        "DELETE /b/k HTTP/1.1\r\nHost: example\r\n\r\n",
        "GET /b/k HTTP/1.1\r\nHost: example\r\n folded\r\n\r\n",
    ] {
        let before = request.as_bytes().to_vec();
        assert!(
            matches!(
                try_parse_eligible_request(&before, LIMIT),
                RawParseOutcome::HandoffToHyper
            ),
            "{request:?}"
        );
        assert_eq!(before, request.as_bytes());
    }
    assert!(matches!(
        try_parse_eligible_request(b"GET /b/k HTTP/1.1\r\n", LIMIT),
        RawParseOutcome::NeedMoreBytes
    ));
    assert!(matches!(
        try_parse_eligible_request(b"GET /b/k HTTP/1.1\r\n", 8),
        RawParseOutcome::HandoffToHyper
    ));
    for (request, expected) in [
        ("GET /b/k HTTP/1.1\r\nHost: example\r\n\r\n", true),
        (
            "GET /b/k HTTP/1.1\r\nHost: example\r\nConnection: close\r\n\r\n",
            false,
        ),
        ("GET /b/k HTTP/1.0\r\n\r\n", false),
        ("GET /b/k HTTP/1.0\r\nConnection: keep-alive\r\n\r\n", true),
        (
            "GET /b/k HTTP/1.0\r\nConnection: keep-alive, close\r\n\r\n",
            false,
        ),
    ] {
        match try_parse_eligible_request(request.as_bytes(), LIMIT) {
            RawParseOutcome::Eligible {
                keep_alive,
                consumed,
                ..
            } => {
                assert_eq!(keep_alive, expected);
                assert_eq!(consumed, request.len());
            }
            _ => panic!("expected eligibility: {request:?}"),
        }
    }
}

#[tokio::test]
async fn handoff_replays_prefix_before_live_bytes() {
    let prefix = b"HEAD /b/k HTTP/1.1\r\nContent-Length: 5\r\n\r\nabcdeGET /b/k HTTP/1.1\r\n\r\n";
    assert!(matches!(
        try_parse_eligible_request(prefix, LIMIT),
        RawParseOutcome::HandoffToHyper
    ));
    let (mut writer, reader) = tokio::io::duplex(128);
    writer.write_all(b"tail").await.unwrap();
    writer.shutdown().await.unwrap();
    let mut adapter = PrefixedIo::new(prefix.to_vec(), reader);
    let mut actual = Vec::new();
    adapter.read_to_end(&mut actual).await.unwrap();
    assert_eq!(actual, [prefix.as_slice(), b"tail"].concat());
}

fn sockets() -> (TcpStream, TcpStream) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
    client
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let (server, _) = listener.accept().unwrap();
    server.set_nonblocking(true).unwrap();
    (server, client)
}

fn file(bytes: &[u8]) -> std::fs::File {
    let mut file = tempfile::tempfile().unwrap();
    file.write_all(bytes).unwrap();
    file
}

#[test]
fn full_slice_and_zero_length_transfer_are_exact() {
    let data = b"prefix-abcdefgh-suffix";
    let (server, mut client) = sockets();
    let input = file(data);
    for (offset, len) in [(0, data.len()), (7, 8), (0, 0)] {
        let header = format!("HTTP/1.1 200 OK\r\nContent-Length: {len}\r\n\r\n");
        let started = Instant::now();
        let result = sendfile_response_blocking(
            server.as_fd(),
            header.as_bytes(),
            input.as_fd(),
            offset as u64,
            len as u64,
        );
        assert!(matches!(result, SendOutcome::Complete));
        let mut actual = vec![0; header.len() + len];
        client.read_exact(&mut actual).unwrap();
        assert!(started.elapsed() < Duration::from_secs(2));
        assert_eq!(
            actual,
            [header.as_bytes(), &data[offset..offset + len]].concat()
        );
    }
    client.set_nonblocking(true).unwrap();
    assert_eq!(
        client.read(&mut [0; 1]).unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
}

#[test]
fn header_only_and_xml_responses_allow_socket_reuse() {
    let (server, mut client) = sockets();
    let head = b"HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n";
    let not_modified = b"HTTP/1.1 304 Not Modified\r\n\r\n";
    let error = b"HTTP/1.1 404 Not Found\r\nContent-Length: 8\r\n\r\n";
    for (header, body) in [
        (head.as_slice(), b"".as_slice()),
        (not_modified.as_slice(), b"".as_slice()),
        (error.as_slice(), b"<Error/>"),
    ] {
        assert!(matches!(
            write_all_raw_response(server.as_fd(), header, body),
            SendOutcome::Complete
        ));
    }
    let expected = [
        head.as_slice(),
        not_modified.as_slice(),
        error.as_slice(),
        b"<Error/>",
    ]
    .concat();
    let mut actual = vec![0; expected.len()];
    client.read_exact(&mut actual).unwrap();
    assert_eq!(actual, expected);
}

#[test]
fn slow_reader_receives_complete_multi_megabyte_response() {
    let data: Vec<u8> = (0..4 * 1024 * 1024).map(|i| (i % 251) as u8).collect();
    let input = file(&data);
    let (server, mut client) = sockets();
    let sender = thread::spawn(move || {
        sendfile_response_blocking(server.as_fd(), b"header", input.as_fd(), 0, 4 * 1024 * 1024)
    });
    thread::sleep(Duration::from_millis(100));
    let mut actual = vec![0; data.len() + 6];
    client.read_exact(&mut actual).unwrap();
    assert!(matches!(sender.join().unwrap(), SendOutcome::Complete));
    assert_eq!(&actual[..6], b"header");
    assert_eq!(&actual[6..], &data);
}

#[test]
fn premature_eof_is_fatal() {
    let (server, mut client) = sockets();
    let input = file(b"abc");
    let result = sendfile_response_blocking(server.as_fd(), b"header", input.as_fd(), 0, 4);
    assert!(
        matches!(result, SendOutcome::FatalClose(ref error) if error.kind() == std::io::ErrorKind::UnexpectedEof)
    );
    drop(server);
    let mut received = Vec::new();
    client.read_to_end(&mut received).unwrap();
    assert_eq!(received, b"headerabc");
}

#[test]
fn stalled_peer_stops_on_write_timeout_or_shutdown() {
    let body = vec![b'x'; 16 * 1024 * 1024];
    for cancelled in [false, true] {
        let (server, _client) = sockets();
        let control = SendControl::new(
            Arc::new(AtomicBool::new(cancelled)),
            Duration::from_millis(50),
        );
        let started = Instant::now();
        assert!(matches!(
            write_all_raw_response_with_control(server.as_fd(), b"header", &body, &control),
            SendOutcome::FatalClose(_)
        ));
        assert!(started.elapsed() < Duration::from_secs(3));
    }
}
