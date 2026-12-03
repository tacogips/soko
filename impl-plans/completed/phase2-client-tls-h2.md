# Phase 2: soko-client Rustls HTTPS, HTTP/2, and Custom CA Trust

**Plan ID**: `phase2-client-tls-h2`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-soko-client.md#transport-connection-management-and-capability-guardrails`, `design-docs/specs/command.md#soko-client-global--read-optimization-flags`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-foundation`

---

## Intent and Repository Context

Upgrade `soko-client`'s `HyperTransport`, `SokoClientBuilder`, and `soko-client` CLI to support `https://` endpoints over `rustls` TLS with ALPN `["h2", "http/1.1"]` (automatic HTTP/2 multiplexing and HTTP/1.1 fallback) plus optional custom PEM CA trust (`--ca-cert` / `SOKO_CA_CERT`) while keeping strict certificate verification enabled by default and preserving full Phase 1 `http://` behavior.

### Non-Goals
- Do not add an insecure skip-verify / disable-TLS-verification flag.
- Do not modify `crates/soko-s3-core/` (presigned URLs in `soko-s3-core::sigv4::presign_url` already preserve endpoint scheme).
- Do not modify `crates/soko-server/` or `crates/soko-storage/`.

---

## Target Files and Exact Contracts

### 1. `crates/soko-client/src/transport.rs`
- Imitate existing `HyperTransport` and `AsyncTransport` in `transport.rs:82-140`.
- Implement a dual HTTP/HTTPS connector (`HttpOrHttpsConnector`) wrapping `hyper_util::client::legacy::connect::HttpConnector` and `tokio_rustls::TlsConnector`:
  - Plain `http://` URIs connect via `HttpConnector` (`set_nodelay(true)`).
  - `https://` URIs establish TCP via `HttpConnector`, resolve TLS `ServerName` from URI host (handling both DNS names and IP literals such as `127.0.0.1` / `::1`), perform `TlsConnector::connect`, and wrap the stream in an enum (`MaybeTlsStream::Plain` | `MaybeTlsStream::Tls`) implementing Hyper `Read`, `Write`, and `Connection` (reporting `negotiated_h2()` via ALPN `b"h2"` so `hyper_util::client::legacy::Client` automatically selects HTTP/2 when ALPN negotiates `h2` and HTTP/1.1 otherwise).
- Build `rustls::ClientConfig` using `ring` crypto provider:
  - Load system root certificates via `rustls_native_certs::load_native_certs` (gracefully tolerating empty/partial system stores when custom CA certs are provided) plus any caller-provided PEM certificates parsed via `rustls_pemfile::certs`.
  - Set `alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()]`.
- Extend `HyperTransport`:
  - Keep `pub fn new(max_idle_per_host: usize) -> Self` (default system roots).
  - Add `pub fn with_ca_cert_pem(max_idle_per_host: usize, ca_pem: Option<&[u8]>) -> Result<Self, ClientError>` (fail with `ClientError::Transport` if PEM is provided but contains zero valid certificates or parse error).
  - Configure `Client::builder(TokioExecutor::new()).pool_max_idle_per_host(max_idle_per_host).http2_adaptive_window(true)`.
- HTTP/2 header cleanliness: when sending a request over `HyperTransport`, preserve the full URI authority (`https://host:port/path`) and avoid duplicate/conflicting `Host` headers if Hyper/h2 derives `:authority` from URI while keeping `host` for HTTP/1.1 and SigV4 compatibility.

### 2. `crates/soko-client/src/client.rs`
- Imitate `SokoClientBuilder` in `client.rs:23-120` and `SokoClient::request` in `client.rs:133-196`.
- Add `ca_cert_pem: Option<Vec<u8>>` to `SokoClientBuilder` with builder methods:
  - `pub fn ca_cert_pem(mut self, pem: Vec<u8>) -> Self`
  - `pub fn ca_cert_path(mut self, path: impl AsRef<std::path::Path>) -> Result<Self, ClientError>` (reads PEM bytes at builder call time).
- Update `SokoClientBuilder::build`:
  - Accept `uri.scheme_str() == Some("http") || uri.scheme_str() == Some("https")` (reject other schemes, missing authority, or query string with `ClientError::InvalidUri`).
  - Construct `HyperTransport::with_ca_cert_pem(self.concurrency, self.ca_cert_pem.as_deref())?` when no custom `AsyncTransport` is injected.
- Update `SokoClient::request`:
  - Preserve endpoint scheme (`let scheme = endpoint.scheme_str().unwrap_or("http");`) in `let uri = format!("{scheme}://{host}{path}");` instead of hardcoding `http://`.
  - Ensure SigV4 signs the exact `host` authority matching `:authority` for both `AddressingMode::PathStyle` and `AddressingMode::VirtualHost`.

### 3. `crates/soko-client/src/cli.rs`
- Imitate `--endpoint` / `--cache-dir` global flags in `cli.rs:21-48`.
- Add `#[arg(long, global = true, env = "SOKO_CA_CERT")] ca_cert: Option<PathBuf>` to `Args`.
- In `execute`: if `args.ca_cert` is `Some(path)`, pass it via `builder.ca_cert_path(path)` (map unreadable file or invalid PEM to exit code `2` / `CliError::Invalid` or `ClientError` consistently).

---

## Key Pitfalls and What NOT to Do
- **IP literal SNI/ServerName**: `rustls::pki_types::ServerName::try_from(host)` works for IP addresses (`127.0.0.1`, `::1`) only if brackets are stripped for IPv6 (`[::1]` -> `::1`). Handle IPv6 brackets cleanly.
- **ALPN `negotiated_h2` in `hyper-util` `Connection::connected()`**: If `MaybeTlsStream::connected()` does not call `.negotiated_h2()` when `tls_stream.get_ref().1.alpn_protocol() == Some(b"h2")`, Hyper legacy client will silently downgrade to HTTP/1.1 even when `h2` was negotiated!
- **HTTP/2 `Host` header vs `:authority`**: `hyper`'s HTTP/2 client rejects or misbehaves if a request has both a `host` header and authority URI unless handled cleanly; verify against a real in-process `tokio-rustls` + `hyper::server::conn::http2` test server that SigV4 verification succeeds over negotiated `h2` in both `PathStyle` and `VirtualHost`.
- **Keep `http://` completely untouched**: Do not force TLS on `http://` endpoints.

---

## Tests and Verification
- Add `crates/soko-client/tests/tls_http2.rs` (using `rcgen` self-signed cert for `127.0.0.1` / `localhost` and an in-process `tokio-rustls` + `hyper-util` auto HTTP/1.1+HTTP/2 mock server):
  - `https://` GET/PUT with matching `ca_cert_pem` -> succeeds over negotiated HTTP/2 (`h2`) and HTTP/1.1 (when server advertises only `http/1.1`).
  - `https://` request without trusting self-signed CA -> fails with TLS certificate error (strict verification active).
  - Invalid/empty PEM in `ca_cert_pem` -> fails cleanly in `build()`.
  - `presign_url` with `https://` endpoint -> returns `https://...` URL with valid SigV4 query params.
  - CLI `run_cli` with `--ca-cert <path>` and `SOKO_CA_CERT` env var against mock HTTPS server -> exits `0`; invalid CA path -> exits non-zero.
  - Non-`http`/`https` scheme (e.g. `ftp://...`) -> rejected with `ClientError::InvalidUri`.
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-client-tls-h2 CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-client-tls-h2 RUSTC_WRAPPER= cargo nextest run -p soko-client` -> all existing + `tls_http2` tests pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-client-tls-h2 CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-client-tls-h2 RUSTC_WRAPPER= cargo clippy -p soko-client --all-targets -- -D warnings` -> exit 0.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-client-tls-h2 CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-client-tls-h2 RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/` and parallel Wave 2 workers never contend on build locks.

---

## Completion Criteria
- [x] `HyperTransport` supports `http://` and `https://` via `rustls` with ALPN `["h2", "http/1.1"]` and custom PEM CA trust.
- [x] `SokoClientBuilder` and `SokoClient` preserve `http`/`https` schemes and expose `ca_cert_pem` / `ca_cert_path`.
- [x] `soko-client` CLI accepts `--ca-cert` / `SOKO_CA_CERT`.
- [x] `cargo nextest run -p soko-client` and `cargo clippy -p soko-client --all-targets -- -D warnings` pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 2 execution).

### Session: 2026-12-03 (implementation)
- Implemented the dual HTTP/HTTPS transport with system and custom CA roots, ALPN, client endpoint scheme preservation, and CLI CA option.
- Added in-process TLS and CLI integration tests, including SigV4 verification for path-style and virtual-host HTTP/2 requests.
- Scoped nextest passed 29/29 and clippy passed with exit 0 on final Rust source. Logs: `tmp/phase2-read-acceleration-20261203-1/phase2-client-tls-h2/nextest-agent-final.log` and `tmp/phase2-read-acceleration-20261203-1/phase2-client-tls-h2/clippy-agent-final.log`. Independent review remains pending.
