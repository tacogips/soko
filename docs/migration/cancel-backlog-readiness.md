# Cancel a connect that is still pending

Status: proposed, not reviewed, nothing implemented or run. This revision answers F1 to F5 of the review of `0270a83`.

Base: Soko `f0e6980`, which joins `609835e` and `0270a83`. HTTP `8942a15` has the same production sources as the earlier pin `a186f52`; only an agent guide, the
Quint version, the Raven gitlink and three atomic loads in one test differ. Line numbers of HTTP files below refer to those sources. K1 to K9 and the controls of
[Soko connect cancellation](soko-connect-cancel.md) stay in force.

## 1. Decision

One fixture cannot prove everything here, because on this Darwin host a full loopback listener **resets** a new connection. It does not leave it pending. The claim is
split into two cases, and neither may be quoted for the other.

| Case | What is real | What it proves | What it does not prove |
| --- | --- | --- | --- |
| **Real backlog** (exists, stays) | Listener, 16 fillers, no accept, HEAD, dial, kernel verdict, retry wait | A signal ends an S3 call against a full listener with 1 attempt and 0 retries, whatever the kernel does with the connect | That a pending connect was interrupted |
| **Connect wait** (new) | The same listener and fillers, the socket, `connect` with a genuine EINPROGRESS, the production wait loop, deadline, close and settlement, a signal from another thread | The production loop waits in bounded slices and ends with Cancelled while it waits | That the kernel held the socket in SYN_SENT. Only the readiness answer is withheld, and the report says so |

Three steps, in this order:

- **R**, Soko test code only: synchronize the real case (section 4).
- **H**, HTTP repository: a test of the wait loop and a small entry point that exists in test builds only (section 5).
- **W**, Soko, after H is reviewed and pinned: the Connect wait case at S3 level (section 6).

Soko alone cannot do W. Section 3 says why. Until W has landed, interruption of a pending connect is an **open claim** of the S3 gate.

## 2. What the logs show

56 instrumented samples of the real case. Logging changes the timing, so the rates are not rates of the plain test.

| Observation | `dsdiag239b`, 32 samples | `dslow239`, 24 samples |
| --- | --- | --- |
| Filler connects | 512, all EINPROGRESS (36) | 384, all EINPROGRESS |
| Filler states after the fill | first established, other 15 closed, in every sample | the same |
| HEAD dispatches | 33, all EINPROGRESS, TCP state 2 (SYN_SENT) right after dispatch | 24, all EINPROGRESS |
| First poll of HEAD | always ready, HUP or OUT, logged 15 to 45 µs after dispatch | always ready on the first poll |
| SO_ERROR | 54 (ECONNRESET) in all 33 | 54 in 23, **0 in one** |
| Result of each dial | Connect / Dial, before any signal | 23 Connect / Dial, one Policy_Denied / Dial |
| Test verdict | 31 pass, step 5 fails with 2 attempts and 1 retry | 23 pass, step 9 fails with `Plain_Http_Not_Allowed` 50.8 ms before the signal |

Consequences:

1. **No sample cancelled a connect.** In the 54 passing samples the dial had already failed. The signal then ended the wait before attempt two, and `run` reports
   `attempts - 1`, so 0 retries. Counters, `cancelled` and a fast return look the same as for a cut connect.
2. **Cause of 2/1.** The first backoff is 50 ms (`BACKOFF_BASE_MS`) and the peer signals 50 ms after its thread starts. These two timers race. In step 5 the second
   dispatch came 50.4 ms after the first. The same race explains `ds3back237.log` step 17 and fits `ds3nat237.log`, whose log does not name the mode.
3. **Cause of the early errors.** `ds3back237.log` steps 7, 10, 11, 13 and 15, `ds3stress237b.log` step 84 and `dslow239` step 9 return the policy error about 50 ms before the
   signal. No change of the signal can prevent them. Section 7 has the owner.
4. The earlier text named the signal timer as *the* defect. That was wrong. It causes only the 2/1 failures, and it hides that the pending path is not exercised.

`soko-connect-cancel.md` measured 2.95 s without a signal on this fixture, so a dial was held there. That host and its OS version are not recorded. Do not assume either
behavior. Linux usually drops the SYN instead of resetting, which is not tested here, and the test file builds for Darwin only.

## 3. Why Soko cannot do it alone

- On loopback nothing observed holds a connect: HEAD and 15 of 16 fillers were closed in all 56 samples. A held SYN would need a packet filter, a changed kernel setting
  or a silent host. System changes and traffic off the host are excluded. Repeating until one sample stalls is excluded too, and would prove nothing repeatable.
- The loop is `connect_bounded` (`net_dialer.odin:306`). Its seams `Connect_Ops` and `Dial_Hooks`, and `perform_at`, which accepts them, are `@(private)` in package `http`.
- S3 reaches HTTP through `Hooks.transport`, `http.perform` and `http.perform_with` with a public `Dialer`. `net_dial` takes no seam. A dialer written in Soko
  would replace the loop under test and prove only itself.
- Darwin socket snapshots (the former design) would observe a state that lasts some tens of microseconds. They are dropped, with the libproc binding, its preflight and the queue
  counters. Nothing below needs them.

## 4. Step R: the real case, without the timer race

Only `odin/s3/cancel_test.odin`. Keep `listen(1)` on `127.0.0.1` port 0, 16 retained nonblocking fillers 5 ms apart, no accept, all limits, and every present assertion.

1. **Fillers.** Record the result and errno of each connect. A failed socket, a failed nonblocking call, or an errno other than success or EINPROGRESS fails setup, as in HTTP's
   own fixture. After the fill, poll each filler once with timeout 0 and print how many are open, closed or pending. These later remote outcomes are **diagnostics and never a
   verdict**: 15 of 16 resets are normal here.
2. **Transport hook.** Backlog installs a hook that counts the entry, stores its tick, forwards the unchanged request once to `client_transport(&view, req, allocator)`, which does
   not call hooks, and records the first raw error, phase, status and committed count. It returns the pair untouched.
3. **Sleep hook.** On its first call it publishes `waiting`, then waits at most 1 s, in 1 ms steps, until the peer has requested the signal. Then it returns. `client_sleep` sees the
   signal and `run` ends before attempt two. After 1 s without a signal it sleeps the requested time, so a second attempt starts and the case fails.
4. **Peer.** Wait in 1 ms steps for the first of: `stop`, then return without a signal; `waiting`, then `ask`; 50 ms after transport entry, then `ask`. The last branch serves a
   kernel that holds the connect. Publish `asked` after `cancel_request` has returned.
5. **Verdict.** One transport entry, and exactly one of these shapes: Connect / Dial / status 0 / committed 0 with `waiting` set (*reset, cancelled in the wait*), or Cancelled / Dial /
   status 0 / committed 0 without it (*cancelled during the dial*). Print which. Everything else fails: Policy_Denied, Timeout, another phase, a second entry. An early return leaves
   `p.at` unset or later than the end, which the present assertion rejects.

Both shapes still require `Invalid_Input`, `cancelled`, 1 attempt, 0 retries and the time limits. This is stricter than today and tolerates no failure seen so far. The shape
*cancelled during the dial* is **not** evidence of an interrupted wait: `dial_settle` turns a Connect or a success that lands just before its read of the signal into the same
Cancelled / Dial. That window cannot be seen from outside, so this case makes no claim about it.

**Control without a signal**, `test_full_backlog_without_signal`: same listener and fillers, no signal, `retries = 0`, connect and request limits 1 s. Require `Unavailable`, not cancelled, 1
attempt, 0 retries, one entry, and a raw Connect or Timeout in Dial. It shows what the kernel does when nobody cancels and that Cancelled never appears by itself.

## 5. Step H: smallest provider step

Owner: the HTTP repository, with its own review and commit. The production path does not change.

**Test in package `http`** (`cancel_test.odin`; the private seams suffice). Call `perform_at` with `net_dialer()` against a real `listen(1)` with 16 fillers. Setup, dispatch, peer check
and close stay real. Only `Connect_Ops.poll` is supplied:

- It records the entry tick, the descriptor and the requested time.
- It polls a **copy** of the descriptor entry with timeout 0 and records the first wait at which the kernel was ready, with the flags. It never reads SO_ERROR.
- It sleeps the requested time and returns 0, "not ready yet".

A separate thread requests the signal once the third wait has begun, so two full slices have passed. The seam never requests it itself. This differs from the present `.Poll` row, where
dispatch is scripted and the poll function sets the signal.

| Variant | Expected |
| --- | --- |
| Signal after the third wait began | Cancelled / Dial / 0 / 0, under 1 s, one dispatch with EINPROGRESS, one close, every requested wait 1 to 10 ms |
| Signal present, never requested, connect limit 250 ms | Timeout / Dial, waits still at most 10 ms, one close |
| No signal pointer, connect limit 250 ms | Timeout / Dial, waits up to 100 ms, one close |
| The seam passes the real poll result through, no signal | The kernel's own verdict, never Cancelled, one close |

**Entry point for other packages**, beside the existing TLS stall fixture in `net_dialer.odin`:

```odin
when #config(HTTP_CONNECT_WAIT_FIXTURE, false) {
	// Test builds only. Everything except the readiness answer is the production dial.
	Connect_Wait :: struct {
		user: rawptr, // lifetime: the caller owns it until the call returns
		poll: proc(user: rawptr, pfd: posix.pollfd, ms: libc.int) -> libc.int,
		dispatch_errno: posix.Errno, // set by the entry point
		dispatches, closes: int, // counted by the entry point
	}
	perform_connect_wait_fixture :: proc(req: Request, w: ^Connect_Wait, allocator: mem.Allocator) -> (Response, Failure)
}
```

It calls `perform_at` with `net_dialer()` and `Dial_Hooks` whose `dispatch` and `close` forward to the real ones and count, and whose `poll` passes `pfd` by value. No `setup`, `connect` or
`connected_peer` override. A nil `w` or `w.poll` returns Invalid_Input / Validate and opens nothing. Without the define neither name exists, and ordinary builds keep their public API and code.

**Related finding for the same owner.** `test_cancel_connect_full_backlog` in HTTP also signals after 50 ms, and one `perform` has no retry wait to hide a reset. By source it must fail when its
dial is reset, because the call returns before the signal. No supplied log runs it. Keep its real listener, and let the new test carry the pending claim.

## 6. Step W: the S3 case

Add `Connect_Wait` to `Peer_Mode`, compiled in when `HTTP_CONNECT_WAIT_FIXTURE` is set. It shares the listener, fillers, limits and verdict code of Backlog. Its transport hook
calls `http.perform_connect_wait_fixture` with the request exactly as S3 built it, including `limits.cancel`. Its wait function is the one of section 5. Its peer calls `ask` when the third wait has begun,
or returns on `stop`.

Required in every sample:

- All Backlog assertions: `Invalid_Input`, `cancelled`, 1 attempt, 0 retries, status 0, no accept, `p.at` set and not after the end, under 1 s.
- One transport entry, one dispatch with EINPROGRESS, one close. Immediate success, a refusal or EINTR means the case did not run as intended, and it fails without a second try.
- Raw Cancelled / Dial / 0 / 0. The seam never reports ready, so `dial_settle` has no Connect or success to rewrite. It could rewrite only Timeout, at the 5 s limit, and the 1 s limit excludes that.
- At least three waits, each of 1 to 10 ms. **At most one** wait begins after `asked`: the loop may have read the signal just before the request, and its next read must end it. This
  replaces a bound on a snapshot-to-signal gap.
- Print the wait count, the signal-to-return time, and `kernel ready at wait N, flags F`. On this host N should be 1. The line keeps a reader from taking the case for a stalled SYN.

Gate wiring in `scripts/check-soko-s3.py`: add `-define:HTTP_CONNECT_WAIT_FIXTURE=true` to the one `odin test` command of `package_tests`. The number of builds and runs stays the same.
`test_cancel_leaves_nothing` and `test_cancel_is_prompt` iterate over all modes, so both take the new one. When their environment variable selects them, they must first assert that the define is set.
A gate built without it then fails instead of skipping. `test:storage`, the TLS fixture and the smoke program build without the define and stay as they are.

## 7. What the gate still depends on

**Policy error, HTTP F2.** The denial site is established by source and by `dslow239` step 9: the connect succeeded with SO_ERROR 0, `peer_is_loopback` ran, and its lookup failed. The two
other denial sites depend only on the URI and the opt-in, which are constant here. In five of the 33 instrumented dials the state read 4 (established) after the poll and 0 after SO_ERROR, so a connection can
appear and vanish in this window. The owner is the separate HTTP design `connected-peer-lookup.md`. It is not changed here.

- Steps R and W **do not remove** this failure from the real case. Such a sample fails, and must. One gate takes 10 Backlog samples for each build mode (1 package, 4 leak, 5 prompt) plus the
  control, so it cannot be relied on to pass before F2 is fixed and pinned.
- The recorded lookup errno is **22 (EINVAL)**. It was read with `posix.errno()` after `net.peer_endpoint` had returned, so it may be stale. The F2 table treats only ENOTCONN, ECONNRESET and
  ECONNABORTED as a lost connection. If 22 is genuine, F2 as written keeps this incident a policy error and the real case stays red. The F2 owner must settle this on the target. Soko must not add
  a tolerance, a retry or a skip for it.
- The Connect wait case ends before the peer lookup and does not depend on F2.

## 8. Acceptance

Nothing here was run. The coordinator owns every build, run and verdict. Keep complete logs with exit codes.

**Unchanged:** all modes and their counts, effects, stages and file checks; 5 s client limits; 30 s and 4900 to 6500 ms for `Abort_Limit`; under 1 s for every other case; the median of five below 100 ms with its
21-sample controls, 5 ms busy rule, 500 ms pause and 20 s cutoff; equal descriptors (0 to 4095, sockets included) and threads after a warm-up and three rounds, within 1 s; fatal bad-memory tracking;
the second TLS dial. No sample is repeated because it failed.

**Negative controls.** Apply each in a scratch copy, one log each:

| Change | Must fail |
| --- | --- |
| C1, `lim.cancel = nil` in `send_once` | Connect wait, by the time limit. The real case does **not** catch this when the kernel resets, because the dial has failed before the signal. Handshake, part, completion and page still do |
| No signal check inside the connect loop | Connect wait and HTTP's first variant |
| Slice cap of 10 ms removed | Connect wait, by wait length |
| Loop reads the signal only before every tenth wait | Connect wait, by waits after `asked` |
| Signal requested before the dispatch | Connect wait: fewer than three waits |
| Seam returns the real poll result | Connect wait on this host: reset instead of Cancelled |
| Dropped or doubled close in the connect path | Close count, and the leak run for a dropped one |
| Old 50 ms timer, and a sleep hook that does not wait for `asked`, with 60 ms added before `ask` | Real case: 2 attempts, 1 retry |
| Forced raw Policy_Denied | Real case and its control |
| Accept the connections, so HEAD waits for an answer | Real case: the phase is not Dial |
| Define missing from the gate build | Leak and prompt runs, by their first assertion |
| C8, 150 ms in `run_cancelled` | Prompt run, for both cases |

Also exercise a failed filler setup and a failed worker start. Both must send no HEAD, leave `p.at` unset and close every descriptor.

**Ownership.** The case frame owns the signal, records, client, view, listener and fillers, and joins the peer before it reads plain fields. Fields read by another thread before the join are atomic.
The request thread alone runs the hooks and the seam. HTTP alone closes the request socket. The peer never touches it.

**Models and proofs.** No transition changes. `http.qnt` has the cancel at the poll point, and `s3.qnt` has the cancel between exchanges. Neither covers time, sockets or threads, and this design claims no new formal coverage.

**Documents at implementation.** `soko-connect-cancel.md` sections 1 and 8 and `odin/s3/tests.md` must say which case proves what, and that C1 is caught by Connect wait, not by the real backlog.

## 9. Findings of the review

| Finding | Answer |
| --- | --- |
| F1 cause | Corrected in section 2 from two diagnostic runs. Section 4 removes the timer race; section 7 names the failure that remains |
| F2 policy error | Site established, owner named, dependency and the open errno stated in section 7. No change in this slice |
| F3 strict fillers | Measured: 15 of 16 are reset. Only local errors fail setup; remote outcomes are diagnostics |
| F4 Cancelled in Dial | The real case no longer claims an interrupted wait. In Connect wait the seam leaves no Connect or success to rewrite |
| F5 Darwin inspection | Removed. No snapshot, binding or layout is needed |

Open: independent review of this text; the F2 decision on errno 22; the HTTP step with its review and pin; implementation, native runs and controls. The installed compiler's handling of the `when` blocks was not tried.
