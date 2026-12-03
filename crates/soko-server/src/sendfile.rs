//! HTTP/1 framing and blocking, bounded zero-copy response primitives.

use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, RawFd};
use std::pin::Pin;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use bytes::{Buf, Bytes};
use http::{Method, StatusCode};
use soko_s3_core::types::HttpRequestHead;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

/// Replays already-read bytes before reading the underlying connection.
pub struct PrefixedIo<T> {
    prefix: Bytes,
    inner: T,
}

impl<T> PrefixedIo<T> {
    /// Construct a connection that first returns `prefix`.
    pub fn new(prefix: impl Into<Bytes>, inner: T) -> Self {
        Self {
            prefix: prefix.into(),
            inner,
        }
    }

    /// Recover the underlying connection.
    pub fn into_inner(self) -> T {
        self.inner
    }
}

impl<T: AsyncRead + Unpin> AsyncRead for PrefixedIo<T> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if !self.prefix.is_empty() && buf.remaining() != 0 {
            let len = self.prefix.len().min(buf.remaining());
            buf.put_slice(&self.prefix[..len]);
            self.prefix.advance(len);
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for PrefixedIo<T> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, data)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// Result of inspecting a buffered HTTP request without consuming it.
#[derive(Debug)]
pub enum RawParseOutcome {
    NeedMoreBytes,
    Eligible {
        head: HttpRequestHead,
        keep_alive: bool,
        consumed: usize,
    },
    HandoffToHyper,
    Eof,
}

/// Inspect request framing. The caller must additionally verify the object route before writing.
pub fn try_parse_eligible_request(buf: &[u8], max_header_bytes: usize) -> RawParseOutcome {
    let Some(end) = buf.windows(4).position(|w| w == b"\r\n\r\n").map(|n| n + 4) else {
        return if buf.len() >= max_header_bytes {
            RawParseOutcome::HandoffToHyper
        } else {
            RawParseOutcome::NeedMoreBytes
        };
    };
    if end > max_header_bytes {
        return RawParseOutcome::HandoffToHyper;
    }
    let Ok(text) = std::str::from_utf8(&buf[..end - 4]) else {
        return RawParseOutcome::HandoffToHyper;
    };
    let mut lines = text.split("\r\n");
    let Some(line) = lines.next() else {
        return RawParseOutcome::HandoffToHyper;
    };
    let mut parts = line.split(' ');
    let (Some(method), Some(target), Some(version), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return RawParseOutcome::HandoffToHyper;
    };
    let method = match method {
        "GET" => Method::GET,
        "HEAD" => Method::HEAD,
        _ => return RawParseOutcome::HandoffToHyper,
    };
    if target.is_empty() || target.parse::<http::Uri>().is_err() {
        return RawParseOutcome::HandoffToHyper;
    }
    let default_keep_alive = match version {
        "HTTP/1.1" => true,
        "HTTP/1.0" => false,
        _ => return RawParseOutcome::HandoffToHyper,
    };
    let mut headers = Vec::new();
    let mut content_length_seen = false;
    let mut close = false;
    let mut keep_alive = false;
    for line in lines {
        let Some((name, value)) = line.split_once(':') else {
            return RawParseOutcome::HandoffToHyper;
        };
        let Ok(name) = http::header::HeaderName::from_bytes(name.as_bytes()) else {
            return RawParseOutcome::HandoffToHyper;
        };
        let value = value.trim_matches([' ', '\t']);
        if http::HeaderValue::from_str(value).is_err() {
            return RawParseOutcome::HandoffToHyper;
        }
        if name == http::header::TRANSFER_ENCODING
            || name == http::header::EXPECT
            || name == http::header::UPGRADE
        {
            return RawParseOutcome::HandoffToHyper;
        }
        if name == http::header::CONTENT_LENGTH {
            if content_length_seen || value != "0" {
                return RawParseOutcome::HandoffToHyper;
            }
            content_length_seen = true;
        }
        if name == http::header::CONNECTION {
            for token in value.split(',').map(str::trim) {
                close |= token.eq_ignore_ascii_case("close");
                keep_alive |= token.eq_ignore_ascii_case("keep-alive");
            }
        }
        headers.push((name.as_str().to_owned(), value.to_owned()));
    }
    let hosts: Vec<_> = headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("host"))
        .collect();
    if hosts.len() > 1
        || (version == "HTTP/1.1" && hosts.is_empty())
        || hosts
            .first()
            .is_some_and(|(_, value)| soko_s3_core::auth::parse_valid_host_header(value).is_err())
    {
        return RawParseOutcome::HandoffToHyper;
    }
    RawParseOutcome::Eligible {
        head: HttpRequestHead {
            method,
            uri: target.to_owned(),
            headers,
        },
        keep_alive: !close && (default_keep_alive || keep_alive),
        consumed: end,
    }
}

/// Exact response transfer result. Fatal errors require dropping the connection.
#[derive(Debug)]
pub enum SendOutcome {
    Complete,
    FatalClose(io::Error),
}

/// Serialize a response head, supplying a single connection policy header.
pub fn format_http1_headers(
    status: StatusCode,
    headers: &[(String, String)],
    keep_alive: bool,
) -> Vec<u8> {
    let mut result = format!(
        "HTTP/1.1 {} {}\r\n",
        status.as_u16(),
        status.canonical_reason().unwrap_or("")
    );
    for (name, value) in headers {
        if !name.eq_ignore_ascii_case("connection")
            && !name.contains(['\r', '\n'])
            && !value.contains(['\r', '\n'])
        {
            result.push_str(name);
            result.push_str(": ");
            result.push_str(value);
            result.push_str("\r\n");
        }
    }
    result.push_str(if keep_alive {
        "Connection: keep-alive\r\n\r\n"
    } else {
        "Connection: close\r\n\r\n"
    });
    result.into_bytes()
}

/// Cancellation and idle timeout for blocking socket writes.
#[derive(Clone)]
pub struct SendControl {
    cancelled: Arc<AtomicBool>,
    idle_timeout: Duration,
}

impl SendControl {
    /// Creates transfer controls, including an injectable idle timeout.
    pub fn new(cancelled: Arc<AtomicBool>, idle_timeout: Duration) -> Self {
        Self {
            cancelled,
            idle_timeout,
        }
    }

    fn check(&self) -> io::Result<()> {
        if self.cancelled.load(Ordering::Acquire) {
            Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "server shutdown",
            ))
        } else {
            Ok(())
        }
    }
}
impl Default for SendControl {
    fn default() -> Self {
        Self::new(Arc::new(AtomicBool::new(false)), Duration::from_secs(30))
    }
}

fn wait_writable(fd: RawFd, control: &SendControl) -> io::Result<()> {
    let mut pollfd = libc::pollfd {
        fd,
        events: libc::POLLOUT,
        revents: 0,
    };
    let started = Instant::now();
    loop {
        control.check()?;
        if started.elapsed() >= control.idle_timeout {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "socket write timed out",
            ));
        }
        // SAFETY: pollfd points to one initialized pollfd and remains valid during the call.
        let result = unsafe { libc::poll(&mut pollfd, 1, 100) };
        if result > 0 {
            return Ok(());
        }
        if result < 0 {
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }
}

fn write_all(fd: RawFd, mut data: &[u8], control: &SendControl) -> io::Result<()> {
    while !data.is_empty() {
        control.check()?;
        // SAFETY: data is a valid readable buffer and fd is borrowed for this call.
        let n = unsafe { libc::write(fd, data.as_ptr().cast(), data.len()) };
        if n > 0 {
            data = &data[n as usize..];
            continue;
        }
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::WriteZero,
                "socket write returned zero",
            ));
        }
        let err = io::Error::last_os_error();
        match err.kind() {
            io::ErrorKind::Interrupted => continue,
            io::ErrorKind::WouldBlock => wait_writable(fd, control)?,
            _ => return Err(err),
        }
    }
    Ok(())
}

/// Write a complete header and memory body on a blocking worker.
pub fn write_all_raw_response(
    sock_fd: BorrowedFd<'_>,
    header_bytes: &[u8],
    body_bytes: &[u8],
) -> SendOutcome {
    write_all_raw_response_with_control(sock_fd, header_bytes, body_bytes, &SendControl::default())
}

/// Write a raw response using injectable shutdown and timeout controls.
pub fn write_all_raw_response_with_control(
    sock_fd: BorrowedFd<'_>,
    header_bytes: &[u8],
    body_bytes: &[u8],
    control: &SendControl,
) -> SendOutcome {
    match write_all(sock_fd.as_raw_fd(), header_bytes, control)
        .and_then(|()| write_all(sock_fd.as_raw_fd(), body_bytes, control))
    {
        Ok(()) => SendOutcome::Complete,
        Err(err) => SendOutcome::FatalClose(err),
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
struct CorkGuard(RawFd);

#[cfg(any(target_os = "macos", target_os = "linux"))]
impl CorkGuard {
    fn new(fd: RawFd) -> Self {
        set_cork(fd, 1);
        Self(fd)
    }
}
#[cfg(any(target_os = "macos", target_os = "linux"))]
impl Drop for CorkGuard {
    fn drop(&mut self) {
        set_cork(self.0, 0);
        #[cfg(target_os = "macos")]
        {
            let empty: [u8; 0] = [];
            // SAFETY: the socket is borrowed for this guard's lifetime and the pointer
            // is valid for zero bytes. XNU needs this send to flush after TCP_NOPUSH.
            unsafe {
                let _ = libc::send(self.0, empty.as_ptr().cast(), 0, 0);
            }
        }
    }
}
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn set_cork(fd: RawFd, value: libc::c_int) {
    #[cfg(target_os = "macos")]
    let option = libc::TCP_NOPUSH;
    #[cfg(target_os = "linux")]
    let option = libc::TCP_CORK;
    // SAFETY: value points to an initialized integer of the declared length.
    unsafe {
        libc::setsockopt(
            fd,
            libc::IPPROTO_TCP,
            option,
            (&value as *const libc::c_int).cast(),
            std::mem::size_of_val(&value) as libc::socklen_t,
        );
    }
}

/// Send a bounded file slice after completely writing the header on a blocking worker.
pub fn sendfile_response_blocking(
    sock_fd: BorrowedFd<'_>,
    header_bytes: &[u8],
    file_fd: BorrowedFd<'_>,
    file_offset: u64,
    file_len: u64,
) -> SendOutcome {
    sendfile_response_with_control(
        sock_fd,
        header_bytes,
        file_fd,
        file_offset,
        file_len,
        &SendControl::default(),
    )
}

/// Send a file slice using injectable shutdown and timeout controls.
pub fn sendfile_response_with_control(
    sock_fd: BorrowedFd<'_>,
    header_bytes: &[u8],
    file_fd: BorrowedFd<'_>,
    file_offset: u64,
    file_len: u64,
    control: &SendControl,
) -> SendOutcome {
    if file_len == 0 {
        return write_all_raw_response_with_control(sock_fd, header_bytes, &[], control);
    }
    match sendfile_inner(
        sock_fd.as_raw_fd(),
        header_bytes,
        file_fd.as_raw_fd(),
        file_offset,
        file_len,
        control,
    ) {
        Ok(()) => SendOutcome::Complete,
        Err(err) => SendOutcome::FatalClose(err),
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn sendfile_inner(
    sock: RawFd,
    headers: &[u8],
    file: RawFd,
    offset: u64,
    mut remaining: u64,
    control: &SendControl,
) -> io::Result<()> {
    let mut offset = libc::off_t::try_from(offset)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "file offset out of range"))?;
    // Validate the complete range before emitting any bytes.
    let end = u64::try_from(offset)
        .ok()
        .and_then(|n| n.checked_add(remaining));
    if end.and_then(|n| libc::off_t::try_from(n).ok()).is_none() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "file range out of bounds",
        ));
    }
    let _guard = CorkGuard::new(sock);
    write_all(sock, headers, control)?;
    while remaining > 0 {
        control.check()?;
        let chunk = remaining.min(16 * 1024 * 1024);
        #[cfg(target_os = "linux")]
        {
            // SAFETY: offset is an initialized, writable offset and both descriptors are borrowed.
            let n = unsafe { libc::sendfile(sock, file, &mut offset, chunk as usize) };
            if n > 0 {
                remaining -= n as u64;
                continue;
            }
            if n == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "file shorter than response",
                ));
            }
            let err = io::Error::last_os_error();
            match err.kind() {
                io::ErrorKind::Interrupted => continue,
                io::ErrorKind::WouldBlock => wait_writable(sock, control)?,
                _ => return Err(err),
            }
        }
        #[cfg(target_os = "macos")]
        {
            let mut sent = chunk as libc::off_t;
            // SAFETY: sent is a writable length, descriptors are borrowed, and hdtr is null.
            let status =
                unsafe { libc::sendfile(file, sock, offset, &mut sent, std::ptr::null_mut(), 0) };
            let err = if status == -1 {
                Some(io::Error::last_os_error())
            } else {
                None
            };
            if sent < 0 || sent as u64 > chunk {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "invalid sendfile progress",
                ));
            }
            if err.as_ref().is_some_and(|e| {
                !matches!(
                    e.kind(),
                    io::ErrorKind::Interrupted | io::ErrorKind::WouldBlock
                )
            }) {
                return Err(err.unwrap());
            }
            remaining -= sent as u64;
            offset = offset.checked_add(sent).ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidData, "sendfile offset overflow")
            })?;
            if remaining == 0 {
                return Ok(());
            }
            match err {
                Some(e) if e.kind() == io::ErrorKind::WouldBlock => wait_writable(sock, control)?,
                Some(_) => continue,
                None if sent as u64 != chunk => {
                    return Err(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "file shorter than response",
                    ));
                }
                None => {}
            }
        }
    }
    Ok(())
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn sendfile_inner(
    _sock: RawFd,
    _headers: &[u8],
    _file: RawFd,
    _offset: u64,
    _remaining: u64,
    _control: &SendControl,
) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "sendfile unsupported on this platform",
    ))
}
