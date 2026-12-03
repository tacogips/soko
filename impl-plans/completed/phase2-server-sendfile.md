# Phase 2: OS sendfile() Zero-Copy Transfer and Raw HTTP/1.1 Framing Engine

**Plan ID**: `phase2-server-sendfile`
**Status**: Ready
**Design Reference**: `design-docs/specs/design-storage-engine.md#sendfile--http11-framing-contract-phase-2`, `design-docs/user-qa/qa-storage-defaults.md` (#4), Step 3 finding `P2-HTTP-FRAMING`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-foundation`

---

## Intent and Repository Context

Implement the self-contained raw HTTP/1.1 request-framing gate, `PrefixedIo` Hyper handoff adapter, and OS-specific `sendfile()` zero-copy transfer engine in `crates/soko-server/src/sendfile.rs` with thorough loopback socket tests. On macOS (Darwin), strictly enforce the approved `qa-storage-defaults.md` #4 contract: `TCP_NOPUSH` + explicit header completion loop + bounded `sendfile(fd, s, offset, &len, NULL, 0)` with `hdtr = NULL` and `0`-byte GET bypass. On Linux, use `TCP_CORK` + `sendfile`. Enforce the Step 3 `P2-HTTP-FRAMING` unified body-free gate before any raw response bytes are written.

### Non-Goals
- Do not modify `server.rs`, `ops_object.rs`, `cli.rs`, or `soko-storage` here (wired in Wave 4 `phase2-server-wiring`).
- Never use non-null `sf_hdtr` on Darwin (prohibited per `qa-storage-defaults.md` #4).
- Never implement full HTTP/1.1 request-body or chunked-encoding parsing in `sendfile.rs`; hand off ineligible requests intact to Hyper via `PrefixedIo`.

---

## Target Files and Exact Contracts

### 1. `crates/soko-server/src/sendfile.rs`
- `PrefixedIo<T>`:
  - Holds `prefix: BytesMut` (or `Bytes` + cursor) and `inner: T`.
  - Implements `tokio::io::AsyncRead` (drains `prefix` in exact byte order before delegating to `inner`) and `tokio::io::AsyncWrite` (delegates directly to `inner`).
- Unified body-free HTTP/1.1 request-framing parser (`P2-HTTP-FRAMING`):
  ```rust
  pub enum RawParseOutcome {
      NeedMoreBytes,
      Eligible { head: HttpRequestHead, keep_alive: bool, consumed: usize },
      HandoffToHyper, // leave read_buf completely untouched!
      Eof,
  }
  pub fn try_parse_eligible_request(buf: &[u8], max_header_bytes: usize) -> RawParseOutcome
  ```
  - Scans for `\r\n\r\n` within `max_header_bytes` (default 64 KiB; exceeding returns `HandoffToHyper`).
  - Parses request line (`METHOD SP TARGET SP HTTP/1.x`). Only `GET` and `HEAD` with `HTTP/1.1` or `HTTP/1.0` can be `Eligible`; all other methods (`PUT`, `POST`, `DELETE`, etc.) or malformed lines return `HandoffToHyper` without advancing `buf`.
  - Inspects ALL header lines before returning `Eligible`:
    - Any malformed header line, obs-fold, non-UTF8, or invalid header name -> `HandoffToHyper`.
    - Any `Transfer-Encoding`, `Expect`, or `Upgrade` header -> `HandoffToHyper`.
    - `Content-Length`: absent -> OK; if present, MUST appear at most once and parse strictly as ASCII `"0"` (`0u64`, rejecting `""`, `"+0"`, `"0, 0"`, duplicate `Content-Length`, or any value `> 0`) -> any other case returns `HandoffToHyper`!
    - Computes `keep_alive` per RFC 9112 (`HTTP/1.1` default `true` unless `Connection` contains `close`; `HTTP/1.0` default `false` unless `Connection` contains `keep-alive` and not `close`).
  - **Crucial invariant**: `HandoffToHyper` NEVER modifies `buf` and MUST be decided BEFORE any raw response bytes are written to the socket.
- Response serialization & OS zero-copy transfer (runs on blocking I/O pool with exclusive socket ownership):
  ```rust
  pub enum SendOutcome {
      Complete,         // exact header (+ body/file) written; eligible for keep-alive if negotiated
      FatalClose(io::Error), // mid-header/mid-body error or premature file EOF -> drop socket immediately
  }
  ```
  - `pub fn format_http1_headers(status: StatusCode, headers: &[(String, String)], keep_alive: bool) -> Vec<u8>` (includes `Connection: keep-alive` or `Connection: close`).
  - `pub fn write_all_raw_response(sock_fd: BorrowedFd<'_>, header_bytes: &[u8], body_bytes: &[u8]) -> SendOutcome`: writes complete `header_bytes` then complete `body_bytes` (empty for `HEAD`/`304`/`0`-byte `GET`; full S3 XML body for direct non-`HEAD` errors) using `poll(POLLOUT)` on `EAGAIN` and retry on `EINTR` without changing `O_NONBLOCK`.
  - `pub fn sendfile_response_blocking(sock_fd: BorrowedFd<'_>, header_bytes: &[u8], file_fd: BorrowedFd<'_>, file_offset: u64, file_len: u64) -> SendOutcome`:
    - If `file_len == 0`: **bypass `sendfile` completely** and delegate to `write_all_raw_response(sock_fd, header_bytes, &[])` (critical for Darwin where `*len == 0` means send-to-EOF!).
    - **macOS (`#[cfg(target_os = "macos")]`)**:
      1. Best-effort `setsockopt(sock, IPPROTO_TCP, TCP_NOPUSH, 1)` with RAII guard that ALWAYS clears `TCP_NOPUSH = 0` on exit.
      2. Complete 100% of `header_bytes` via explicit `write()` loop (`EINTR` retry, `EAGAIN`/`EWOULDBLOCK` wait via `libc::poll(POLLOUT)` without toggling `O_NONBLOCK`); on error/0-write return `SendOutcome::FatalClose` without calling `sendfile`.
      3. Loop while `remaining > 0`: set `requested = remaining.min(MAX_SENDFILE_CHUNK)` (checked `<= off_t::MAX`, strictly `> 0`, e.g., `16 MiB`), `mut len = requested as libc::off_t`; call `libc::sendfile(file_fd, sock_fd, current_offset as libc::off_t, &mut len, std::ptr::null_mut(), 0)`.
      4. Inspect `status` and `sent = len as u64` separately:
         - On `status == 0` or (`status == -1` and `errno` in `[EINTR, EAGAIN]`): consume `sent` **exactly once** (`current_offset = checked_add(sent)`, `remaining -= sent`; fail with `FatalClose` if `sent > requested`).
         - If `remaining == 0`: drop `TCP_NOPUSH` guard (flushes socket) and return `SendOutcome::Complete`.
         - If `status == -1 && errno == EINTR`: continue loop.
         - If `status == -1 && errno == EAGAIN`: `poll(POLLOUT)` then continue loop.
         - If `status == 0`: if `sent == requested` continue loop; if `sent < requested` (premature file EOF!) return `SendOutcome::FatalClose(UnexpectedEof)`.
         - Any other `status == -1`: return `SendOutcome::FatalClose(last_os_error())`.
    - **Linux (`#[cfg(target_os = "linux")]`)**:
      1. Best-effort `TCP_CORK = 1` with RAII guard clearing `TCP_CORK = 0`.
      2. Explicit header completion write loop (`EINTR`/`EAGAIN` + `poll(POLLOUT)`).
      3. Loop `libc::sendfile(sock_fd, file_fd, &mut off, chunk)` until `remaining == 0`; on `n == 0` (premature file EOF) return `SendOutcome::FatalClose(UnexpectedEof)`; on `EINTR`/`EAGAIN` retry / `poll(POLLOUT)`.

---

## Key Pitfalls and What NOT to Do
- **Do NOT toggle `O_NONBLOCK`** on a Tokio-registered `TcpStream` fd; keep it non-blocking and use `libc::poll` with `POLLOUT` on `EAGAIN` inside the blocking helper!
- **Do NOT use `sf_hdtr` on Darwin**: always pass `std::ptr::null_mut()` for the 5th argument of `libc::sendfile`.
- **Do NOT call Darwin `sendfile` with `file_len == 0`**: `0` tells Darwin to transmit the entire file to EOF; always bypass when `file_len == 0`.
- **Do NOT consume `read_buf` before verifying eligibility**: on `HandoffToHyper`, `PrefixedIo` must replay every byte from byte 0 of the ineligible request.
- **Always clear `TCP_NOPUSH`/`TCP_CORK` via Drop guard** so keep-alive connections never stall waiting for cork flush!

---

## Tests and Verification
- Add `crates/soko-server/tests/sendfile_framing.rs`:
  - `try_parse_eligible_request` matrix (`P2-HTTP-FRAMING`):
    - Body-free `GET` and `HEAD` (no `Content-Length` or single `Content-Length: 0`) -> `Eligible`.
    - `HEAD` with `Content-Length: 5` + body + pipelined `GET` -> `HandoffToHyper` leaving `buf` intact so `PrefixedIo` replays exact bytes to Hyper.
    - `GET` with `Transfer-Encoding: chunked` or `Content-Length: 10` or duplicate `Content-Length: 0` or `Expect: 100-continue` -> `HandoffToHyper` leaving `buf` intact.
    - `PUT` / `POST` / `DELETE` -> `HandoffToHyper`.
  - Loopback TCP socket tests exercising real OS `sendfile_response_blocking`:
    - Full file transfer and sub-file slice (`offset > 0`, simulating `Packed` segment slice and `206 Range`) -> exact headers + exact slice bytes, no leakage before/after slice.
    - `0`-byte `GET` on non-empty file -> bypasses `sendfile`, sends exact `Content-Length: 0` headers and zero body bytes.
    - `HEAD` (`200` with `Content-Length: <size>`) and `304` -> zero wire body bytes, keep-alive connection stays synchronized for next request.
    - Direct error response with XML body -> writes full headers + full XML body, keep-alive reuse works for next request.
    - Multi-MiB payload under slow reader backpressure -> exercises `EAGAIN`/`poll(POLLOUT)` and delivers byte-exact payload.
    - Premature file EOF (advertised `file_len` > actual file remaining bytes) -> returns `SendOutcome::FatalClose` (never `Complete`).
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-server-sendfile CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-sendfile RUSTC_WRAPPER= cargo nextest run -p soko-server --test sendfile_framing` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-server-sendfile CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-sendfile RUSTC_WRAPPER= cargo clippy -p soko-server --test sendfile_framing --lib -- -D warnings` -> exit 0.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-server-sendfile CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-sendfile RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/` and parallel Wave 2 workers never contend on build locks.

---

## Completion Criteria
- [x] `PrefixedIo` and unified body-free `try_parse_eligible_request` gate implemented per `P2-HTTP-FRAMING`.
- [x] Darwin (`TCP_NOPUSH` + header loop + `hdtr=NULL` bounded `sendfile` + 0-byte bypass) and Linux (`TCP_CORK` + `sendfile`) implemented cleanly with RAII cork/nopush guards and `poll(POLLOUT)` on `EAGAIN`.
- [x] All `sendfile_framing` tests and clippy pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 2 execution).

### Session: 2026-12-03 implementation
- Implemented the framing parser, prefix replay adapter, raw response writer, and bounded Darwin/Linux transfer primitives; added loopback framing and transfer tests. Route authorization and connection integration remain with `phase2-server-wiring`.
- Required verification remains blocked on concurrently modified sibling files: `crates/soko-client/src/transport.rs` fails compilation and `crates/soko-storage/src/io_ops.rs` fails Clippy. Final attempt logs are in `tmp/phase2-read-acceleration-20261203-1/phase2-server-sendfile/nextest-final.log` and `clippy-final.log`. Re-run both plan commands after those files are repaired; completion criteria remain unchecked pending passing verification and review.

### Session: 2026-12-03 verification redispatch
- The scoped `sendfile_framing` nextest gate passed 6/6 and scoped Clippy passed with `-D warnings`; complete logs are `tmp/phase2-read-acceleration-20261203-1/phase2-server-sendfile/nextest-redispatch.log` and `clippy-redispatch.log`. The earlier sibling compilation and lint blockers are resolved on the current shared tree. Formal review and downstream wiring remain separate workflow steps.

### Session: 2026-12-03 TCP_NOPUSH repair
- Addressed `SENDFILE-NOPUSH-FLUSH-001`: a macOS zero-byte send triggers flush after clearing TCP_NOPUSH; the loopback test now verifies sequential exact responses on one open socket with a two-second deadline.
- Scoped nextest passed 6/6 in 0.142 seconds; scoped Clippy and rustfmt check passed. Complete logs: `tmp/phase2-read-acceleration-20261203-1/phase2-server-sendfile/nextest-nopush-repair.log`, `clippy-nopush-repair.log`, and `rustfmt-nopush-repair.log` in the same directory. Independent review remains pending.
