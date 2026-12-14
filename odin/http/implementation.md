# odin/http implementation notes

## Verification

Run `mise run test:http` and `mise run test:tls` from the repository root.
Both prepare the local Odin TLS package via `scripts/prepare_tls.py`.
The coordinator verified 52 native tests with 100 required Quint ITF
histories, 42 Lean theorems and nine TLS loopback cases. The fixtures
include a TCP FIN in the middle of a TLS record and separate handshake
and body stalls. The ITF comparison exercises the phase model. Real
I/O is checked by the socket and TLS tests.

A zero-byte receive on a nonempty request now yields unexpected EOF in
the local TLS package. A zero-byte write yields a short write. The deadline
guard publishes its timeout before waking the socket and rechecks the
deadline atomically. Connection success, final response headers and each
payload advance immediately rearm the guard.

## Round 2 changes (review.md findings)

| # | Change |
| --- | --- |
| 1 | `classify_tls` maps only certificate alerts (`Unknown_Ca`, `Bad_Certificate`, `Certificate_Expired/Revoked/Unknown`, `Unsupported_Certificate`, `Unrecognized_Name`) to `Tls_Validation`; other alerts and `General_Error` to `Tls_Protocol`; `TCP_*_Error.Timeout/Would_Block` to `Timeout`; other TCP and `io.Error` to `Socket_Io`; `Allocator_Error` to `Allocation`. `tls_read` maps `Close_Notify` to `Io_Status.Eof` (so mid-body it is `Truncated`) and timeouts to `Timeout`; delivered bytes win over a sticky error. |
| 2 | `Would_Block` on blocking sockets is a timeout (macOS reports `SO_RCVTIMEO` as `EAGAIN`). `tcp_set_timeout` raises sub-microsecond budgets to 1 µs and returns `false` on failure; `wait_budget` surfaces that as `Socket_Io`. |
| 3 | `net_dial` runs resolution, a nonblocking `connect` bounded by `poll(2)` plus `SO_ERROR`, and the TLS handshake inside one connect budget, itself `min(connect, request)` and measured from the start of the call (`Conn.start`). Resolution failures are `Resolution`, expiry is `Timeout`, refusal is `Connect`. A guard thread (`Guard`) calls `net.shutdown` (never `close`) at the active deadline; `exchange` moves the deadline through `Conn.set_deadline`. The guard is cancelled and joined before the descriptor is closed (`tcp_close`, `tls_close`, handshake failure). The deadline is rechecked immediately after `tls.client_handshake`, and after a failed read/write/EOF, a passed deadline or fired guard reports `Timeout`. Plaintext dials re-verify the connected peer with `net.peer_endpoint`. `SO_NOSIGPIPE` is set (sends already use `MSG_NOSIGNAL`). |
| 4 | Tests: fake-clock deadline, trickle and idle-reset tests; boundary tests; file-fault tests; signed-wire, stall, trickle and reset loopback tests; guard cancel/join tests; TLS fixture cases above. |
| 5 | `tls.client_handshake` receives `runtime.heap_allocator()` (thread safe) and offers only ALPN `http/1.1`. `perform_with` sets `context.allocator` so dialers allocate from the caller's allocator; all allocations are checked and reported as `Allocation`. Slices later passed to `delete` (request head, response head `raw` and `fields`, response body) are exactly sized copies. |
| 6 | A custom `Decide_Proc` memory limit is clamped by `min(limit, max_response or max_error)`. `validate_region` `fstat`s every source and sink and requires `S_ISREG`. After a blocking `pwrite` the idle deadline is checked before it is reset. `pread`/`pwrite` retry `EINTR`. |
| 7 | `build_request_head` enforces 8 KiB lines and 128 fields (including generated ones) as well as 64 KiB. `normalize_limits` rejects negative durations; deadline arithmetic is overflow checked (`deadline_add`). URI: a final label of only digits or `0x` hex digits is parsed as strict IPv4 or rejected (`0x7f000001`, `foo.123`, `127.1`); ports with a leading zero are rejected. |
| 8 | Quint and `model.odin` add chunk size/data/CRLF and trailer phases, a cap chosen from 0..2, explicit socket ownership (`sock`, `opened`, `closed`; EOF and timeout only with an open socket, failures before a dial close nothing) and a Bad_Framing action. `itf_test.odin` replays Quint ITF traces step by step against `m_step`. |
| 9 | `consume` in Lean carries the same `committed <= limit` guard as Odin; `parseU64` rejects the empty digit list; base 10 and 16 instances at `2^64 - 1` are stated. |
| 10 | EINTR retries, ALPN, `SO_NOSIGPIPE`, early return in the head builder, numbering below. |

Interpretation of "cancellation": there is no caller-driven cancel API. The
cancellation in this package is the deadline guard's shutdown at expiry and
the cancel-and-join of that guard on every exit path; both have integration
tests (`test_guard_*`, the stall tests).

## Files

| File | Role |
| --- | --- |
| `types.odin` | Errors, phases, limits, `Request`, `Response`, `Decision`, file regions |
| `numeric.odin` | `checked_step`, `parse_u64`, `consume` (mirrored by the Lean proofs) |
| `uri.odin` | Strict URI/authority validation, IPv4/IPv6 literals, loopback and plaintext policy |
| `request.odin` | Exact request-head builder, header validation, Content-Length handling |
| `decoder.odin` | Pure incremental response decoder (head, interim, fixed, chunked, trailers) |
| `exchange.odin` | Synchronous send/receive over an abstract `Conn`; sinks, deadlines, gate |
| `perform.odin` | `perform_with` (injectable `Dialer`) and `perform` (core:net) |
| `net_dialer.odin` | TCP `Conn` over `core:net`, bounded dial, deadline `Guard` |
| `tls_gate.odin` | Odin TLS adapter with OS trust by default, error classification, optional caller-provided store |
| `model.odin` | Independent pure lifecycle transition function and safety predicate |
| `proofs/Verified.lean` | Standalone proofs of the arithmetic |
| `specs/http.qnt` | Quint lifecycle model (`safe` invariant) |
| `http_test.odin` | Offline tests: numeric, URI, wire bytes, framing, fake-clock deadlines, files, model |
| `limits_test.odin` | Boundary, file-fault, TLS classification and URI tests |
| `loopback_test.odin` | Real-socket peers: success, stalls, trickle, resets, guard lifecycle |
| `itf_test.odin` | Quint ITF replay against `model.odin` |
| `../../tests/tls/` | TLS fixture client and Python loopback peers |

## Behaviour

- One call is one attempt on one fresh connection (`Connection: close`). No
  redirects, retries, re-signing, pooling or decompression. 3xx/4xx/5xx are
  returned as responses with status and owned head.
- Request head: method, SP, original path+query slice, `HTTP/1.1`, then caller
  fields byte-for-byte in order. Exactly one `Host` equal to the authority is
  required. `Connection`, `Upgrade`, `Expect`, `Trailer`, `Transfer-Encoding`
  are rejected. `Content-Length` must equal the source length, or is appended
  for non-empty bodies and empty PUT/POST. Nonempty HEAD is rejected.
- Plaintext needs `allow_plain` and a literal `127.0.0.0/8` or `::1`. DNS names
  (including `localhost`) and IPv4-mapped IPv6 are refused before any dial.
- Decoder: strict CRLF, token names, no obs-fold, 64 KiB aggregate head, 8 KiB
  line, 128 fields, at most 4 interim heads, 101 rejected. Duplicate/list/signed
  or overflowing `Content-Length`, repeated or non-`chunked` `Transfer-Encoding`,
  and both together are rejected. HEAD/204/304 finish at the blank line.
  Close-delimited bodies are rejected. Chunk extensions are unsupported; chunk
  size line capped at 128 bytes; chunk metadata capped by `Limits.max_meta`;
  trailers capped at 16 KiB / 64 fields with framing/routing names rejected.
  EOF before the final delimiter is `Truncated`. Surplus after completion is
  ignored (connection closed).
- Sinks: the `Decide_Proc` sees the borrowed final head and returns Reject,
  Memory or File (region, tighter limit, optional exact length). Default: 2xx to
  memory capped by `max_response`, other statuses by `max_error`. Declared
  lengths over the cap fail before any write. File writes use `pwrite` at
  `offset + count`; zero progress is `File_Io`; a failure reports `committed`.
- Deadlines: the connect budget (resolution, TCP, TLS; default 10 s) is nested
  inside the request budget (default 60 s from the start of the call, through
  upload and the final head), then an idle budget that resets only on decoded
  payload bytes. Timeouts are applied through `Conn.set_timeout`, interrupted
  at the deadline by the guard through `Conn.set_deadline`, and rechecked
  against a monotonic clock between operations and after uninterruptible calls.

## Known gaps and deviations from design.md

1. **Uninterruptible calls.** Hostname resolution (`core:net` resolver, which
   also allocates on `context.temp_allocator`), the OS trust evaluation inside
   `tls.client_handshake` and local file I/O cannot be interrupted. The deadline
   is rechecked as soon as each returns and the call fails closed; there is no
   hard wall-clock promise for them (design.md says the same). Resolution is
   `core:net`'s `/etc/resolv.conf`/hosts path, not a macOS-specific resolver.
2. File regions use a raw descriptor (`File_Region.fd: i32`) with
   `core:sys/posix` `pread`/`pwrite`/`fstat` rather than `core:os`.
3. Model and spec are hand-mirrored, not generated. Equivalence is checked by
   ITF replay when a Quint trace is supplied and by exhaustive exploration of
   `m_step`. The embedded ITF sample only exercises the reader and comparison.
4. Not covered by tests: peer-reset repetition counts descriptors only through
   the peer observing the client close (`Peer.client_closed`), not a global fd
   count, because the Odin test runner runs tests on parallel threads. A TLS
   handshake that stalls inside OS trust evaluation cannot be tested offline.
5. The 100 ms `tls.close` wait and the guard's 2 ms polling slice add a few
   milliseconds to every call.

## Proof scope

`Verified.lean` proves, for any bound `M` (instantiated at `U64_MAX = 2^64 - 1`
for bases 10 and 16 by `parse_dec_u64`/`parse_hex_u64`): the overflow test is
equivalent to "next value fits" (`fits_iff`), digit parsing returns exactly the
mathematical value or rejects only when it exceeds the bound (`parse_some`,
`parse_none`), nonempty parsing (`parseU64_some`/`parseU64_none`, empty list
rejected), checked consumption with Odin's explicit `committed <= limit` guard
preserves the cap even without that hypothesis (`consume_some_total`,
`consume_over_cap_rejected`), and any partition of an accepted length yields
the same total (`consumeAll_some`, `partition_same_total`). Arithmetic only. It
does not cover the decoder state machine, TLS, OS timing or file behaviour, and
Odin conformance is only spot-checked by vector tests in `test_numeric_vectors`.
