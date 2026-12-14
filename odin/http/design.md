# Signed S3 HTTP/1.1 transport

Design review for macOS and Odin dev-2026-12. The unit of work is one synchronous exchange on one fresh connection. This document specifies future code and checks. No checks below are claimed as passing.

## Contract review and scope

Paths below are relative to the repository root. The first three references are under `.raven/soko-baseline/crates/`.

| Source | Consequence for this boundary |
| --- | --- |
| `soko-s3-core/src/{types,protocol,sigv4}.rs` | Receive a method, absolute URI and ordered header pairs after addressing, escaping and signing. Return numeric status and header pairs. Retain repeated metadata so the caller can detect duplicate ETag or Last-Modified fields. |
| `soko-client/src/{client,transport}.rs` | One invocation equals one attempt. The client signs each attempt and interprets 304 and error bodies. Like `read_validated_range_body`, allow rejection of the final head before any sink write and report the actual decoded byte count. |
| `soko-client/src/{download,upload}.rs` | Allow bounded file regions for parts and ranges. Leave partitioning, checksum validation, retries and publication to the caller. |
| `.raven/bukko-storage/src/storage/s3_soko.rs` | Preserve 404, 401/403, 429 and 5xx for storage mapping. Keep transport and trust failures distinguishable without disclosing credentials or server text. |

Use only Odin core and macOS APIs. No server API, proxy, pool, HTTP/2, redirects, re-signing, decompression, XML parsing, custom roots, curl or Rust runtime. The Rust extra CA option is outside this OS-trust-only scope. No build integration here.

## Exchange and ownership

* Caller lends immutable method, URI, header pairs, limits and an empty source, byte slice or open regular file with offset and exact u64 length. The signed region must remain stable throughout the call. Validate region bounds against file size and platform offsets before connecting. Read positionally, never beyond that region. A short file is an error.
* After validating the final response head, invoke a synchronous caller decision with a borrowed, read-only view. It may reject, select bounded memory, or supply a borrowed writable file region and a tighter limit or exact expected length. This lets a range caller require 206, Content-Range and validator agreement before writing. Default non-2xx bodies go to separate bounded memory, never the object file. A redirect is a response even when Location is present. Never initiate a second request.
* Return an owned head, decoded count and optional owned byte slice on complete success, including complete HTTP error responses. One destroy operation frees all owned results with the supplied allocator. On failure free partial allocations and return a typed error with phase, optional parsed status and bytes committed. No partial memory result. File writes may leave a prefix. Caller owns staging, discard, close and atomic promotion after validation. No borrowed view survives the call.
* Transport owns scratch, resolver operation and socket. Defer cleanup on every exit. Close raw TCP once on plain operation or handshake failure. After successful handshake keep `tls.Socket` at a stable address and call only `tls.close`, which owns TCP and joins its workers. Cancel and join any deadline guard before descriptor reuse. Use a thread-safe allocator for TLS. Never log authorization, URI/query, header values, body, reason phrase or file paths.

## Reviewed invariants

### 1. The peer and wire bytes agree with the signed head

Validate the entire outbound head before I/O. Accept GET, HEAD, PUT, POST and DELETE. Require an absolute HTTPS URI or explicitly allowed HTTP, a valid ASCII DNS name or strict IP literal, valid optional decimal port 1–65535, and a slash-led origin target. Reject userinfo, fragments, raw whitespace or controls, backslashes, malformed escapes, ambiguous numeric addresses and invalid bracket syntax. Require exactly one Host matching the original authority including explicit port. Derive the dial host and TLS identity from that authority, removing port and IPv6 brackets only.

Emit method, one SP, original path and query slice, one SP and HTTP/1.1 followed by CRLF. Preserve slash runs, dot segments, escape case, plus signs, empty query delimiters, duplicate keys and ordering. Emit each input name and value byte-for-byte in order with colon-space separator and CRLF. Validate token names and reject controls except horizontal tab in field values. Never fold, trim, sort or merge signed fields. Reject caller Connection, Upgrade, Expect, Trailer and Transfer-Encoding. Accept a single decimal Content-Length equal to the exact source length or append it when absent for a supplied body or empty PUT/POST. Reject nonempty HEAD. Append Connection close and a blank line. Loop over short writes without duplication. No chunk encoding or payload transformation.

### 2. Application bytes require an authorized connection

Plaintext requires both a per-call opt-in and a literal 127.0.0.0/8 or ::1, checked again against the connected peer. Refuse DNS names including localhost, mapped addresses and non-loopback destinations before dialing HTTP. The flag never weakens HTTPS.

Use `core:net` TCP and `core:crypto/tls.client_handshake` with the nonempty original host, nil store, verification enabled and no secret logger. Offer only HTTP/1.1 or omit ALPN. Reject any other negotiation. The installed `crypto/tls/tls_client.odin` suppresses SNI for IPs but passes the host to verification. `crypto/cert_store/system_darwin.odin` uses SecPolicyCreateSSL with that host and SecTrustEvaluateWithError. Require successful verification before sending even the request line. No fallback on trust, name or protocol errors.

### 3. Parsing is independent of read boundaries

Use a pure incremental decoder with a consumed count. Preserve unread suffixes across states, including the first body bytes received with the head. Each step consumes input, changes phase, requests more input or terminates. A terminal result cannot change. No next response is parsed after completion.

* Bound outbound head and aggregate inbound heads separately at 64 KiB each, including CRLF. Limit each line to 8 KiB and each head to 128 fields. Require strict CRLF, HTTP/1.1, three decimal status digits in 100–599, token names, no whitespace before colon, no obs-fold or invalid controls. Keep ordered fields and use ASCII case-insensitive lookups. Skip at most four interim 1xx heads, reject 101. Require a final head.
* Reject repeated or comma-list Content-Length, invalid unsigned decimal, overflow, repeated Transfer-Encoding, any coding except a single case-insensitive chunked, and any combination of both framing fields. Ignore outer SP/HTAB only in parsed views. Reject framing fields on 1xx and 204. HEAD, 204 and 304 end at the final blank line. Preserve legal representation lengths on HEAD/304 even above the body cap. Never wait for EOF or deliver payload for these cases.
* Otherwise require explicit length or chunked framing. Reject close-delimited responses because EOF alone cannot establish completeness. Length zero completes immediately. For fixed length, deliver exactly that many bytes. For chunked, parse nonempty unsigned hex, consume exactly that chunk and its CRLF, then repeat. Zero enters trailers directly. Require the final empty trailer line. For this subset reject extensions, framing or routing trailers and malformed trailers. Validate then discard other trailers separately, never merge into the head. Bound trailers at 16 KiB and 64 fields, chunk-size lines at 128 bytes and aggregate chunk metadata at a configurable finite limit (default 8 MiB).
* Completion occurs at the framing boundary. Ignore any surplus beyond it by closing the single-use connection. EOF or TLS close before final framing completes means truncation, including missing trailer terminators. A timeout remains a timeout. Never infer success from a matching expected byte count alone.

### 4. Resource limits precede allocation and delivery

Require finite upload and decoded response caps per call. Proposed memory ceiling is 16 MiB by default, with non-2xx capped further at 1 MiB as in the Rust client. Allow larger explicitly bounded file transfers using fixed 64 KiB scratch. Apply the minimum relevant cap before allocation or writing. Check the full declared fixed length or each new chunk against remaining capacity. Check expected length at completion and reject known mismatches before delivery. No allocation proportional to an unchecked wire value.

Maintain `committed <= limit` and `remaining = declared - committed` for fixed transfers. Check `n <= limit - committed` before adding. Count only actual progress, including partial file writes. Check conversions to int and signed file offsets separately. A zero-progress write fails. Distinguish invalid input, policy denial, resolution, connect, TLS validation, TLS protocol, timeout, socket I/O, invalid framing, unsupported framing, truncation, limit, head rejection, length mismatch, file I/O and allocation failures.

### 5. Waiting has a bound

Use monotonic deadlines. Default connect budget is 10 s including resolution, TCP and TLS, nested inside 60 s from start through upload and final head. Default body idle budget equals the request budget and resets only on decoded payload progress. Bound final chunk metadata with the same idle timer. Validate durations and deadline arithmetic. Check deadlines between partial operations.

Use cancellable macOS resolution and nonblocking connect with bounded readiness wait and socket error check. Set send/receive timeouts and suppress SIGPIPE. Core TLS switches TCP to blocking mode. A per-call timer must interrupt blocked socket work via shutdown at the active deadline, never close a descriptor owned elsewhere. Synchronize progress, timeout and terminal state. Socket timeouts alone cannot bound a trickling handshake. OS trust evaluation and local file calls may be uninterruptible. Recheck time on return and fail closed on expiry. Do not promise a hard wall-clock bound for these OS calls.

## Verification plan

Keep future sources under `odin/http`. Keep generated executables, temporary files, proof output, model traces and complete logs under `.raven`. These obligations are independent.

* Standalone Lean 4 in `proofs/Verified.lean` with no runtime linkage, admits or added axioms. For base 10 or 16 and valid digit d, prove that `a <= (2^64 - 1 - d) / base` iff the mathematical next value fits u64. Induct over nonempty valid digits to prove exact value or overflow rejection. Prove that checked consumption preserves the cap and that any partition of an accepted length yields the same total and remainder. Mirror zero, maximum and first-overflow vectors in Odin. These theorems cover arithmetic only.
* Quint in `specs/http.qnt` models validation, dial, trust or authorized plain, send, interim/final head, sink decision, fixed body, chunk size/data/CRLF, trailers and terminal cleanup. Include EOF, timeout, rejection and partial progress actions. Record op and inputs in post-state, initially init. Check `safe` for no unauthorized send, at most one attempt, no delivery before acceptance or on HEAD, bounded counts, success only at a valid boundary, and terminal cleanup exactly once. Explore small caps including zero. Replay decoded inputs against the independent pure Odin transition function and compare phase, authorization, counts, outcome and ownership after every step. Retain seed and trace on divergence. Minimize and replay before and after a fix, checking in only a confirmed regression under package tests.
* Neither method proves real TLS, OS timing or file behavior. Exercise those separately with offline integration tests.

## Acceptance matrix

| Case | Stimulus | Required observation |
| --- | --- | --- |
| Signed wire | Capture a loopback request with explicit port, repeated headers, Range, If-Match, token, Authorization and `/a//../%2f+%20?k=&k=2&z` plus a separate trailing question mark case | Byte comparison of request line, fields, delimiter and binary body against independent fixtures |
| Local policy | Opt-in absent, localhost, mapped IPv6, non-loopback literal, bad Host, CRLF injection, malformed URI, mismatched source length | Rejected before any dial. Test with a counting fake dialer |
| Loopback success | Explicit IPv4 and IPv6 loopback, short sends and fragmented receives, empty PUT and binary GET | One connection per call, exact bytes, no leaked resources |
| TLS rejection | Loopback-only TLS fixture with untrusted self-signed leaf matching the host. Separately test wrong name with an isolated test anchor and valid matching control | Real certificate validation errors, zero HTTP bytes. No global trust edits or verification bypass |
| Memory and files | Stream a nonzero file region larger than scratch both ways, embedded NUL, empty source, short reads/writes, source shrinks, destination fails | Exact region and count, untouched neighboring bytes, bounded memory, failure leaves only reported prefix |
| Head gate | 100 then 206, invalid range or duplicate ETag, HEAD with huge length and open peer, 204, 304 | Final head retained, rejection writes nothing, bodyless cases finish immediately |
| HTTP outcomes | 301/307 with Location, 404, 403, 429, 503 and oversized XML | One attempt, status preserved, error bytes isolated and capped, no secrets in diagnostics |
| Fragmentation | Split fixed and multi-chunk messages at every byte boundary and coalesce head with body. Include mixed-case hex and trailers | Identical decoded bytes and final state for every partition |
| Truncation | Close at each incomplete prefix of head, fixed data, chunk size, data, CRLF and trailers | No success even after all expected payload bytes but before final delimiter |
| Invalid framing | Duplicate or conflicting lengths, TE plus CL, unsupported coding, bad digits, overflow, folded fields, bare LF, illegal trailers, missing framing | Typed failure before unsafe allocation or delivery |
| Bounds | Exact limit and one over for heads, lines, field counts, interim heads, chunks, trailers, memory, file offsets and cumulative payload | Boundary accepted where valid, excess rejected before crossing cap |
| Deadlines and cleanup | Fake clock for resolution/connect and trickle. Loopback stalls during TLS, upload, head, body and trailers. Repeat failures and peer resets | Correct phase, idle resets only on progress, no SIGPIPE termination, worker or descriptor leak |

Use finite test-only scripted peers bound to ephemeral loopback ports, joined before test exit. A macOS TLS fixture may use OS APIs with local test identities and no external issuer or revocation URLs. Keep any test anchor confined to a test-only verifier. Exercise the production nil-store path for untrusted-chain rejection. Use offline isolation and no public DNS. A failed TCP connection or malformed TLS record does not count as a certificate rejection.

## Future foreground checks

Run from the repository root after implementation with locally installed tools and offline mode. Capture combined stdout and stderr for each command to a distinct complete log in `.raven/http/` and record its exit status, absolute log path and model seed where applicable. Missing logs, incomplete runs and unexecuted checks remain unverified.

```sh
mkdir -p .raven/http
export MISE_OFFLINE=1
mise exec -- lean odin/http/proofs/Verified.lean
mise exec -- raven-quint check odin/http/specs/http.qnt
mise exec -- quint run odin/http/specs/http.qnt --invariant=safe --seed=42 --max-samples=1000 --max-steps=80
mise exec -- odin test odin/http -out:.raven/http/http-tests
```

The coordinator owns integration and the full suite. No package code, model, proof or test executable is delivered in this design step.
