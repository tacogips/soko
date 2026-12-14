# Independent Review of `odin/http` and `tests/tls` (Round 2)

**Verdict: Approved (with Minor Follow-Up Notes)**

All ten findings from the Round 1 review (Findings 1–4 blocking, 5–8 medium, 9–10 low) have been fixed and independently verified against the current sources, `odin/http/design.md`, and the Rust S3/Bukko contracts (`.raven/soko-baseline/crates/soko-client/src/client.rs`, `.raven/bukko-storage/src/storage/s3_soko.rs`). Both `mise run test:http` and `mise run test:tls` pass cleanly offline with zero tracked memory leaks, 100 real Quint ITF traces replayed against `model.odin`, clean Lean 4 axiom audit, and macOS system frameworks only.

Two non-blocking follow-up items remain: a narrow deadline-guard handoff window at phase transitions (`net_dial` -> `exchange`, and `.Head_Ready`/`.Data` -> `wait_budget`) that fails closed with `.Timeout` if hit, plus stale "NOT VERIFIED" status text in `odin/http/tests.md` and `odin/http/implementation.md`.

---

## Independent Verification Runs

All checks were executed offline (`MISE_OFFLINE=1`) in the foreground from `/Users/taco/gits/tacogips/soko` against the current sources:

| Check | Command | Exit | Log | Result |
| --- | --- | --- | --- | --- |
| Full HTTP suite (`build:tls`, Lean, Quint, 100-trace ITF replay, Odin tests) | `MISE_OFFLINE=1 mise run test:http` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-test-http.log` | `axiom audit ok` (66 decls, 42 theorems); Quint `--seed=12345` 1000 samples / 100 ITF traces `[ok]`; 52/52 Odin tests passed, no tracked leaks |
| Full TLS loopback suite + linked libraries | `MISE_OFFLINE=1 mise run test:tls` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-test-tls.log` | 9/9 passed (`untrusted`, `wrong-host`, `trusted` w/ clean `close_notify`, `garbage`, `reset`, `eof`, `stall`, `truncated`, `body-stall`); macOS frameworks + `libSystem.B.dylib` only |
| Odin typecheck + vet | `MISE_OFFLINE=1 mise exec -- odin check odin/http -vet -no-entry-point` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-check.log` | Clean |
| Odin native tests + vet + memory tracking (kept binary) | `MISE_OFFLINE=1 mise exec -- odin test odin/http -vet -keep-executable -define:HTTP_ITF_COUNT=100 -out:.raven/http/review-r2-http-tests` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-odin-test.log` | 52/52 passed, no tracked leaks |
| Linked libraries (`http` test binary) | `otool -L .raven/http/review-r2-http-tests` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-otool.log` | Only macOS `CoreFoundation`, `Security`, `Foundation`, `libSystem.B.dylib` (no curl/Rust) |
| Lean standalone check | `MISE_OFFLINE=1 mise exec -- lean odin/http/proofs/Verified.lean` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-lean.log` | Clean |
| Raven Lean axiom audit | `MISE_OFFLINE=1 mise exec -- bin/raven-lean prove odin/http/proofs/Verified.lean` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-raven-lean.log` | `axiom audit ok` (66 declarations, 42 theorems, standard axioms only) |
| Quint syntax/type check | `MISE_OFFLINE=1 mise exec -- bin/raven-quint check odin/http/specs/http.qnt` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-quint-check.log` | Clean |
| Independent Quint simulation | `MISE_OFFLINE=1 mise exec -- quint run odin/http/specs/http.qnt --invariant=safe --seed=42 --max-samples=1000 --max-steps=80 --out-itf=.raven/http/review-r2-trace.itf.json` | `0` | `/Users/taco/gits/tacogips/soko/.raven/http/review-r2-quint-run.log` | `[ok] No violation found` (`--seed=42`, 1000 samples) |

> **Public API compatibility with `odin/s3`**: All symbols consumed by `odin/s3` (`perform`, `Request`, `Response`, `Failure`, `Field`, `Head`, `Decision`, `Decide_Proc`, `File_Region`, `Source`, `Limits`, `Method`, `Error`, `DEFAULT_ERROR_CAP`, `default_limits`, `method_name`, `head_destroy`, `response_destroy`) preserve their exact signatures and field layouts. Running `odin check odin/s3` currently fails solely due to an unrelated missing `Fail_Allocator` type in `odin/sigv4/oom_sweep_test.odin` (outside `odin/http` scope), with zero diagnostics against `odin/http`.

---

## Round 1 Findings Recheck

| # | Round 1 Finding | Status | Verification Summary |
| --- | --- | --- | --- |
| 1 | TLS error classification, `Close_Notify`, TLS timeouts (`tls_gate.odin`) | **Resolved** | `classify_tls` maps only certificate alerts (`Unknown_Ca`, `Bad_Certificate`, `Certificate_Expired`, `Certificate_Revoked`, `Certificate_Unknown`, `Unsupported_Certificate`, `Unrecognized_Name`) to `.Tls_Validation`, other `Protocol_Error`/`General_Error` to `.Tls_Protocol`, `TCP_*_Error.Timeout`/`.Would_Block` to `.Timeout`, other TCP/`io.Error` to `.Socket_Io`, and `Allocator_Error` to `.Allocation`. `tls_read` maps `Close_Notify` -> `.Eof` (so mid-body becomes `.Truncated`) and `.Timeout`/`.Would_Block` -> `.Timeout`; delivered bytes win over sticky errors. Verified by `test_tls_error_classification` and all 9 `mise run test:tls` cases. |
| 2 | macOS `Would_Block` timeout misclassification & sub-µs timeout truncation (`net_dialer.odin`, `exchange.odin`) | **Resolved** | `recv_status`/`send_status` map `.Would_Block` to `.Timeout`; `tcp_set_timeout` rejects `d <= 0`, clamps positive `d < 1 µs` to `1 µs`, and checks `net.set_option` errors. Verified by `test_tiny_timeout_is_not_zero` and real loopback stall tests. |
| 3 | Unbounded dial/connect/handshake, unnested connect budget, missing guard & peer loopback recheck (`net_dialer.odin`, `perform.odin`, `exchange.odin`, `tls_gate.odin`) | **Resolved** | `perform_with` nests `min(connect, request)`; `net_dial` captures `start` and passes `Conn.start` to `exchange`; `connect_bounded` uses nonblocking `connect` + `poll(2)` + `SO_ERROR`; `dial_tcp` distinguishes `.Resolution`, `.Timeout`, `.Connect`; `peer_is_loopback` rechecks connected peer via `net.peer_endpoint` for plaintext; `Guard` sets `fired` before calling `net.shutdown` (never `close`), and is stopped and joined before socket close on every exit path; `tls_wrap` rechecks deadline immediately after `tls.client_handshake`. `scripts/prepare_tls.py` (`build:tls`) patches Odin's upstream `core:crypto/tls/tls_buffer.odin` zero-progress `recv`/`send` loops into `.raven/tls` so `shutdown`/FIN unblocks cleanly instead of spinning indefinitely (verified by `eof`, `stall`, and `body-stall` in `tests/tls`). |
| 4 | Defective `test_deadline_and_idle` and missing acceptance-matrix / TLS negative tests | **Resolved** | `test_deadline_and_idle` repaired; 52 native tests (`http_test.odin`, `limits_test.odin`, `loopback_test.odin`, `itf_test.odin`) + 9 TLS fixture cases (`tests/tls/`) now cover fake-clock trickle/idle-reset, real loopback stalls (TLS handshake/body, upload, head, body, trailers), peer resets, exact & +1 boundaries, file faults, signed-wire loopback cases, guard cancel/join, and clean TLS `close_notify` (`suppress_ragged_eofs=False`). |
| 5 | Allocator ownership & TLS thread safety (`tls_gate.odin`, `net_dialer.odin`, `request.odin`, `decoder.odin`, `exchange.odin`) | **Resolved** | `tls.client_handshake` receives thread-safe `runtime.heap_allocator()`; `perform_with` binds `context.allocator = allocator` for dialers; all allocation errors return `.Allocation`; exact-sized slices are allocated for request head, response `head.raw`/`head.fields`, and `resp.body` so `delete` frees exact allocated sizes. Zero tracked leaks across all 52 tests. |
| 6 | Custom `Decide_Proc` cap bypass, `validate_region` `S_ISREG`, post-`pwrite_full` deadline check (`exchange.odin`) | **Resolved** | `.Memory` decisions clamp with `min(decision.limit, default_cap)`; `validate_region` calls `fstat` and enforces `S_ISREG` on both source and sink; `exchange` checks `conn_now(conn) >= idle_deadline` after `pwrite_full` before resetting `idle_deadline`. Verified by `test_custom_decision_cannot_exceed_default_caps`, `test_non_regular_descriptors_rejected`, and `test_file_sink_faults`. |
| 7 | Outbound line/field bounds, negative durations, deadline overflow, ambiguous numeric URIs (`request.odin`, `types.odin`, `uri.odin`) | **Resolved** | `build_request_head` enforces `MAX_LINE_BYTES` (8 KiB) and `MAX_FIELDS` (128 including generated headers); `normalize_limits` rejects negative durations; `deadline_add` prevents signed `i64` overflow; `uri.odin` rejects numeric/hex final labels (`0x7f000001`, `0x7f.0.0.1`, `foo.123`, `127.1`, `2130706433`) and leading-zero ports (`:00443`, `:01`). Verified by `test_outbound_head_limits`, `test_duration_validation`, and `test_uri_ambiguous_numeric_hosts`. |
| 8 | Quint model gaps & missing ITF replay (`specs/http.qnt`, `model.odin`, `itf_test.odin`) | **Resolved** | `http.qnt` and `model.odin` match 1-to-1 across 13 phases, 18 state fields, and 22 actions including `Chunk_Size`/`Chunk_Data`/`Chunk_Crlf`/`Trailers`, `cap` in `0..2`, explicit socket ownership (`sock`, `opened`, `closed`), `Bad_Framing`, and `Eof`/`Timeout` restricted to open sockets. `mise run test:http` generates and replays 100 real Quint ITF traces via `test_itf_replay_generated`. |
| 9 | Lean proof correspondence (`proofs/Verified.lean` vs `numeric.odin`) | **Resolved** | `Http.consume` includes `committed ≤ limit ∧` with unconditional `consume_some_total` and `consume_over_cap_rejected`; `parseU64` rejects `[]`; concrete `U64_MAX = 2^64 - 1` theorems `parse_dec_u64` and `parse_hex_u64` are proved. Axiom audit clean (66 decls, 42 theorems, standard axioms only). |
| 10 | Minor robustness & docs (`EINTR`, ALPN, `SO_NOSIGPIPE`, `head_put` early-return, numbering) | **Resolved** | `pread_full`/`pwrite_full` retry `EINTR`; ALPN `.Http_1_1` is offered and checked; `SO_NOSIGPIPE` is set on Darwin; `head_put` early-returns on error; `implementation.md` numbering fixed. |

---

## Remaining Non-Blocking Findings

### Medium (Follow-Up)

#### 1. Guard deadline handoff windows across phase transitions (`odin/http/net_dialer.odin:274-290`, `odin/http/exchange.odin:246-268`)
- **Connect -> Send/Head window**: `net_dial` starts `Guard` with `deadline = start + l.connect` (`net_dialer.odin:252,274`) and returns `conn` without advancing `Guard` to `start + l.request`. `Guard` is only updated when `exchange` reaches `write_all` -> `wait_budget` (`exchange.odin:58,148`). If dial/handshake finishes just before `connect_deadline`, the guard can fire `net.shutdown` during that handoff and falsely abort with `.Timeout` even though `limits.request` still has time remaining.
- **Head -> Body & idle-reset window**: When `.Head_Ready` transitions to `Phase.Body` (`exchange.odin:246-250`) and computes `idle_deadline`, it does not call `conn.set_deadline(conn.user, idle_deadline)`. If the final head arrives with coalesced body bytes right before `req_deadline`, `Guard` remains armed at the expiring `req_deadline` across `req.decide`, `validate_region`, `reserve(&mem_buf, ...)`, and coalesced `pwrite_full` calls, and can falsely `shutdown` the socket before the next `wait_budget`. Likewise, on `.Data` (`exchange.odin:265-267`), `Guard` retains the pre-progress deadline until the `inner` loop finishes.
- **Impact**: Fails closed with `.Timeout` (no hang, leak, or corruption), so non-blocking, but worth closing.
- **Fix**: In `net_dial`, compute `req_deadline` from `start` and `l.request` and call `guard_set_deadline(&c.guard, req_deadline)` once dialing/TLS succeeds; in `exchange.odin`, call `if conn.set_deadline != nil { conn.set_deadline(conn.user, idle_deadline) }` immediately at lines 250 and 267.

### Low

#### 2. Stale verification status and commands in `odin/http/tests.md` and `odin/http/implementation.md`
- Both `odin/http/tests.md` (`Status: NOT VERIFIED`) and `odin/http/implementation.md` (`Round 2 status: written but not executed`) still reflect the pre-verification state prior to coordinator integration.
- Neither document notes that `odin/http/tls_gate.odin:5` and `odin/http/limits_test.odin:4` import `../../.raven/tls` prepared by `mise run build:tls` (`scripts/prepare_tls.py`), nor that `mise run test:http` replays 100 traces via `.raven/http/trace-{seq}.itf.json` and `-define:HTTP_ITF_COUNT=100`.
- **Fix**: Update `tests.md` and `implementation.md` to record the passing verification runs, the `build:tls` prerequisite for standalone `odin test odin/http`, and the 100-trace ITF replay invocation.

#### 3. Minor defensive hardening opportunities
- **`net_dialer.odin:47` (`guard_start`)**: Does not check whether `thread.create_and_start_with_data` returned `nil`; failing closed (e.g., returning `.Allocation`) avoids running silently without a deadline guard.
- **`net_dialer.odin:234-244` (`dial_tcp`)**: Rechecking `time.tick_now()._nsec >= deadline` between a failed `net.resolve_ip4` and falling back to `net.resolve_ip6` avoids a second blocking DNS call after expiry. (As documented in `implementation.md:115-120`, `core:net` DNS resolution remains a blocking `/etc/resolv.conf` lookup on `context.temp_allocator` rather than cancellable macOS resolution.)
- **`exchange.odin:240-284`**: For fixed-length memory responses, reserving `mem_buf` (`dec.plan.length`) and then allocating an exact-sized `body` copy before `delete(mem_buf)` momentarily peaks at `2 * dec.plan.length` (up to 32 MiB for a 16 MiB body). Allocating a fixed `[]u8` directly when `dec.plan.kind == .Fixed` eliminates the transient 2x peak.
- **`http_test.odin` / `limits_test.odin`**: Adding a fake-clock test where the clock crosses `idle_deadline` during `pwrite_full` would directly exercise the post-write expiry guard at `exchange.odin:258`.
