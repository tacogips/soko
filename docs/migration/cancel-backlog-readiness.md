# Cancel a connect that is still pending

Status: R is implemented and source-reviewed, but neither of its backlog tests has a recorded run. H and F2 are implemented, reviewed and pinned. **W is proposed here: not reviewed,
not implemented, not run.** This revision answers the review of `9144b1e` (section 9).

Base: Soko `cc0cca0`. It contains R (`d640ecb`) and pins HTTP `c0579354d3db0e3a3a90b1030d4e0f2673722606`, which joins F2 and H. Line numbers of HTTP files refer to that commit. K1 to
K9 and the controls of [Soko connect cancellation](soko-connect-cancel.md) stay in force.

## 1. Decision

One fixture cannot prove everything here, because on this Darwin host a full loopback listener **resets** a new connection. It does not leave it pending. The claim is
split into two cases, and neither may be quoted for the other.

| Case | Build | What is real | What it proves | What it does not prove |
| --- | --- | --- | --- | --- |
| **Real backlog** (R, exists) | Default | Everything: listener, 16 fillers, no accept, HEAD, `http.perform`, `posix.poll`, kernel verdict, retry wait | A signal ends an S3 call against a full listener with 1 attempt and 0 retries, whatever the kernel does with the connect | That a pending connect was interrupted |
| **Connect wait** (W, new) | Fixture | The S3 call, retry loop, signing and limits; the listener and fillers; the socket; `connect` with a genuine EINPROGRESS; HTTP's production wait loop, deadline, close and settlement; a signal from another thread | The signal of an S3 client reaches the production connect loop, and the call ends with Cancelled while that loop waits | That the kernel held the socket in SYN_SENT. Only the readiness answer is withheld, and the report says so |

| Step | Owner | State |
| --- | --- | --- |
| **R** (section 4) | Soko test code | `d640ecb`, source review approved. Gate runs open |
| **H** (section 5) and **F2** (section 7) | HTTP | Reviewed at `c057935`, pinned in `cc0cca0`. HTTP's complete package run and formal checks are open |
| **W** (section 6) | Soko test code and one gate script | This text |

Until W has landed and passed, interruption of a pending connect is an **open claim** of the S3 gate. W is an offline regression test on loopback. It is not a model, a proof or formal coverage.

## 2. What the logs show

56 instrumented samples of the real case, taken before R. Logging changes the timing, so the rates are not rates of the plain test.

| Observation | `dsdiag239b`, 32 samples | `dslow239`, 24 samples |
| --- | --- | --- |
| Filler connects | 512, all EINPROGRESS (36) | 384, all EINPROGRESS |
| Filler states after the fill | first established, other 15 closed, in every sample | the same |
| HEAD dispatches | 33, all EINPROGRESS, TCP state 2 (SYN_SENT) right after dispatch | 24, all EINPROGRESS |
| First poll of HEAD | always ready, HUP or OUT, logged 15 to 45 µs after dispatch | always ready on the first poll |
| SO_ERROR | 54 (ECONNRESET) in all 33 | 54 in 23, **0 in one** |
| Result of each dial | Connect / Dial, before any signal | 23 Connect / Dial, one Policy_Denied / Dial |
| Test verdict | 31 pass, step 5 fails with 2 attempts and 1 retry | 23 pass, step 9 fails with `Plain_Http_Not_Allowed` 50.8 ms before the signal |

Later logs:

- `dstyped240.log`, 14 instrumented samples before R: 13 raw Connect with SO_ERROR 54. Step 13 is Policy_Denied / Dial with SO_ERROR 0 and a lookup that returned **`Connection_Closed`** with errno 22
  in the same sample. So errno 22 was not stale there. The final PASS of this log belongs to the diagnostic runner and is no gate verdict.
- `dhtbase240.log`, HTTP before H: all five samples of `test_cancel_connect_full_backlog` returned Connect / Dial 50.1 to 51.9 ms before the signal and failed.
- `htdesc245.log`, HTTP `c057935`, exit 0: HTTP's own test of the entry point that W uses ended Cancelled / Dial after 3 waits of 10 ms, 9.9 ms after the signal. The kernel was ready at wait 1 or 2 in
  the six pending samples of this log. All five dials with the real answer were Connect / Dial.
- `dsorn242.log`, Soko `d640ecb`: three cancellation tests passed. Neither backlog test is among them.

Consequences:

1. **No sample of the real case cancelled a connect.** In the passing samples the dial had already failed. The signal then ended the wait before attempt two, and `run` reports
   `attempts - 1`, so 0 retries. Counters, `cancelled` and a fast return look the same as for a cut connect.
2. **Cause of 2/1.** The first backoff is 50 ms (`BACKOFF_BASE_MS`) and the former peer signalled 50 ms after its thread started. These two timers raced. R removes the race.
3. **Cause of the early policy errors.** The connection was lost before HTTP's peer lookup. F2 repairs the two lookup errors that mean this on Darwin (section 7). `ds3back237.log` steps 7, 10, 11, 13 and 15 and
   `ds3stress237b.log` step 84 have the same result, but their lookup error was never recorded.

`soko-connect-cancel.md` measured 2.95 s without a signal on this fixture, so a dial was held there. That host and its OS version are not recorded. Do not assume either
behavior. The test file builds for Darwin only.

## 3. Why Soko cannot do it alone

- On loopback nothing observed holds a connect. A held SYN would need a packet filter, a changed kernel setting or a silent host. System changes and traffic off the host are excluded.
  Repeating until one sample stalls is excluded too, and would prove nothing repeatable.
- The loop is `connect_bounded` (`net_dialer.odin:319`). Its seams `Connect_Ops` and `Dial_Hooks`, and `perform_at`, which accepts them, are `@(private)` in package `http`.
- The public `Dialer` and `net_dial` take no seam. A dialer written in Soko would replace the loop under test and prove only itself.

So W uses the entry point that HTTP compiles in test builds only (section 5).

## 4. Step R: the real case, as implemented

`odin/s3/cancel_test.odin` at `d640ecb`. **W must not change any of it**: `listen(1)` on `127.0.0.1` port 0, 16 retained nonblocking fillers 5 ms apart, no accept, 5 s limits, the default build.

- **Fillers.** Only a local socket, mode or connect error fails setup. Later remote outcomes are printed and are never a verdict.
- **Signal.** The peer signals when the client enters the retry wait, or 50 ms after transport entry if the dial has not returned by then. One compare and exchange decides between return and fallback. The retry
  hook holds attempt two until the signal has been requested, for at most 1 s. Without it the case fails.
- **Verdict.** One transport entry, a listener that still listens on its endpoint, phase Dial, status and committed 0, and exactly one of: Connect in the retry wait; Connect, with the fallback signal
  after the recorded return; Cancelled, with the fallback signal before the return. Policy_Denied, Timeout and everything else fail. Each shape is printed. None is evidence of an interrupted pending connect.
- **Control without a signal**, `test_full_backlog_without_signal`: nil signal, `retries = 0`, 1 s limits. `Unavailable`, not cancelled, 1 attempt, 0 retries, raw Connect or Timeout in Dial.

Known limit, `R-P2-1` of the implementation review: a stall of 50 ms between HTTP's last read of the signal and the recorded return fails a correct run. It can never pass a wrong one. If it is seen, the verdict is
corrected by review. No sample is repeated and no limit is relaxed.

## 5. Step H: what HTTP provides

Fixed by the pin. The contract that W relies on (`net_dialer.odin:559-601`):

```odin
when #config(HTTP_CONNECT_WAIT_FIXTURE, false) {
	Connect_Wait :: struct {
		user: rawptr,
		poll: proc(user: rawptr, pfd: posix.pollfd, ms: libc.int) -> libc.int,
		dispatch_errno: posix.Errno,
		dispatches, closes: int, // closes counts both socket ownership paths
	}
	perform_connect_wait_fixture :: proc(req: Request, w: ^Connect_Wait, allocator: mem.Allocator) -> (Response, Failure)
}
```

- It resets the three results, then calls `perform_at` with `net_dialer()`, as `http.perform` does. Dispatch and both closes forward to the real operation and count. `poll` gets the entry **by value**. The lookup, the socket setup and the
  clock are not replaced.
- A nil `w` or `w.poll` returns Invalid_Input / Validate and opens nothing. HTTP tests this.
- Without the define neither name exists. A default build that names one does not compile.

HTTP tests the same loop with five pending samples and their 100 ms median, a signal that is never requested, no signal (waits of exactly 100, 100 and 50 ms), the unchanged kernel answer and the isolated descriptor run. 16 of its
fault variants fail as intended and the positive one passes (`htm245.log`). W does not repeat this. It adds the S3 path above the entry point.

## 6. Step W: the S3 case

### 6.1 Two builds

| | Default build | Fixture build |
| --- | --- | --- |
| Define | none | `HTTP_CONNECT_WAIT_FIXTURE=true` |
| Runs | The whole package, `test_cancel_leaves_nothing`, `test_cancel_is_prompt`, with the three present commands unchanged | Only the four tests of section 6.3, by name |
| Real backlog and its control | Yes, with the production `posix.poll` and the plain `net.close` | Not selected |
| Connect wait | The four names return at once. No HTTP fixture name is compiled | Yes |

This replaces the former plan to set the define in the one package build. That would have taken the default build away from the real listener cases in `verify:soko-s3`. Two sets of compile-time flags need two builds,
so each mode gets one more build and no second run of the package.

### 6.2 Code, only in `odin/s3/cancel_test.odin`

1. **Switch.** `CONNECT_WAIT :: #config(HTTP_CONNECT_WAIT_FIXTURE, false)`, private to the file. Only the call into HTTP and the wait function stand in `when CONNECT_WAIT`. In the other branch the transport hook returns
   Invalid_Input / Validate. Write `i32` for `libc.int`: an import that only one branch uses fails `-vet` in the other build.
2. **Mode.** `Peer_Mode` gets `Connect_Wait` in both builds, so that every switch compiles both ways. The `#partial switch` with the attempt and retry counts must name it next to `.Backlog`, because the compiler does not ask for it.
3. **Setup.** The same `listen(1)`, `backlog_fill`, client, view and 5 s limits as Backlog. A failed listener, filler, client or worker sends no request and closes every descriptor, as today.
4. **Transport hook.** Count the entry, store its tick, and record whether `req.limits.cancel` is the client's signal. Pass the request and allocator **unchanged** to `http.perform_connect_wait_fixture`.
   Record the raw failure, the return tick, dispatches, dispatch errno and closes. Return the pair untouched. The sleep hook records that it was entered. It must never be.
5. **Wait function**, in this order: read `asked`; record the requested time, and whether the wait began after `asked`; publish the number of waits begun; check that the descriptor is the one of the first wait and is open and
   nonblocking (`F_GETFL`); poll a **copy** of the entry with timeout 0 and record the first wait at which the kernel was ready, with its flags; sleep the requested time; return 0. It never reads SO_ERROR and never requests the signal.
6. **Peer.** Request the signal when the **third wait has begun**, then publish `asked`. Return without a signal on `stop`. It uses no delay after which a signal is assumed to be right: its 1 ms steps, like the sleep of the wait function, only set the pace.
   The verdict comes from counts, order and typed results. The time limits are upper bounds and never stand for the event.
7. **Shared bodies.** The bodies of the leak and prompt tests become helpers that take one argument: `Connect_Wait` only, or every mode but `Connect_Wait`. The present tests call the second form. Their names, variables, order of modes, counts, limits,
   busy rule and messages stay. A mode added later is then in the default build without an edit.

### 6.3 Tests

| Test | Content |
| --- | --- |
| `test_cancel_connect_wait` | One signalled sample |
| `test_connect_wait_without_signal` | The control below |
| `test_connect_wait_leaves_nothing` | Alone in its process. Both cases once as a warm-up, count, three rounds of both, count. Same range 0 to 4095, sockets included, same thread count, exact equality within 1 s |
| `test_connect_wait_is_prompt` | Alone in its process. Five signalled samples, median below 100 ms, with the present 21-sample controls, 5 ms busy rule, 500 ms pause and 20 s cutoff |

**Guard.** Each of the four first compares the define with the variable `S3_CONNECT_WAIT`:

| Define | `S3_CONNECT_WAIT=1` | Result |
| --- | --- | --- |
| no | no | Return at once. This is the default package run |
| yes | yes | Run |
| no | yes | **Fail**: the gate built without the define |
| yes | no | **Fail**: a fixture build outside its command |

**Signalled sample.** All of these, in every sample:

- S3: `Invalid_Input`, `cancelled`, 1 attempt, 0 retries, status 0, under 1 s from signal to return.
- Order: entry ≤ signal ≤ raw return ≤ S3 return. One transport entry, no retry wait, and the client's own signal in the request.
- Raw: exactly Cancelled / Dial / 0 / 0.
- One dispatch with EINPROGRESS and one close. Immediate success, a refusal or EINTR at dispatch means that the case did not run as intended. It fails, without a second try.
- At least three waits, each of 1 to 10 ms, all on the same open, nonblocking descriptor. **At most one** wait begins after `asked`: the loop may have read the signal just before the request, and its next read must end it.
- The listener still listens on its endpoint, and nothing was accepted. This check is necessary: with readiness withheld, a closed listener can give the same raw result.
- Print the wait count, the signal-to-return time and `kernel ready at wait N, flags F`. N is information, not a verdict. It keeps a reader from taking the case for a stalled SYN.

`dial_settle` can also turn a Timeout into Cancelled. The 5 s connect limit against the 1 s bound, and the limit of one wait after `asked`, exclude that.

**Control without a signal.** The same seam, a signal that is **present and never requested**, no peer thread, `retries = 0`, connect limit 250 ms, request and idle limits 1 s. Require `Unavailable`, not cancelled, 1 attempt, 0 retries, status 0;
raw exactly Timeout / Dial / 0 / 0; one entry, one dispatch with EINPROGRESS, one close; at least one wait and every wait 1 to 10 ms; at least 250 ms and under 1 s from entry to return. It fails if the entry point or the S3 path reports Cancelled by itself.

Neither case reaches the peer lookup, so neither depends on F2.

### 6.4 Gate wiring, at implementation

In `package_tests` of `scripts/check-soko-s3.py`, after the three present commands, inside the same scratch directory and in sequence:

```python
        # A second build: only it contains HTTP's test entry point.
        waiting = out / f"s3-connect-wait-{mode}"
        env = dict(os.environ, RAVEN_OUTPUT_DIR=scratch, S3_CONNECT_WAIT="1")
        run(
            "odin", "test", str(package), "-vet", f"-o:{mode}", "-keep-executable",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_LOG_STATE_CHANGES=true",
            "-define:HTTP_CONNECT_WAIT_FIXTURE=true",
            "-define:ODIN_TEST_NAMES=s3.test_cancel_connect_wait,s3.test_connect_wait_without_signal",
            f"-out:{waiting}", env=env,
        )
        run(str(waiting), "-tests:s3.test_connect_wait_leaves_nothing", env=env)
        run(str(waiting), "-tests:s3.test_connect_wait_is_prompt", env=env)
```

Modes still come from `check_modes.py`. `mise.toml`, `test:storage`, the TLS fixture and the smoke program stay as they are and never set the define. HTTP's second binary uses the same pattern, and `htdesc245.log` shows that a
runtime `-tests:` selects a test outside the compiled `ODIN_TEST_NAMES`. How the runner ends for a name that does not exist was not checked. Section 8 has a control for it.

### 6.5 Command sequence

For the coordinator, from a clean checkout with recursive submodules. Stop at the first failure. Keep one complete log with the exit code for each command.

1. **The pinned HTTP and nothing else.** No copy, no older source, no changed file:

   ```sh
   set -eu
   pin=$(git rev-parse HEAD:vendor/odin-http-client)
   test "$pin" = c0579354d3db0e3a3a90b1030d4e0f2673722606
   head=$(git -C vendor/odin-http-client rev-parse HEAD)
   test "$head" = "$pin"
   state=$(git -C vendor/odin-http-client status --porcelain)
   test -z "$state"
   ```

   A reviewed new pin replaces the hash, and then all evidence of W is collected again.
2. **Prepare** with the present tasks `build:port-raven` and `build:tls`.
3. **Check both forms.** `odin check` may leave out the `#+test` file. The two `odin test -vet` builds in step 4 are its type check.

   ```sh
   odin check odin/s3 -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -no-entry-point
   odin check odin/s3 -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -no-entry-point -define:HTTP_CONNECT_WAIT_FIXTURE=true
   ```

4. **Run** `python -B scripts/check-soko-s3.py` once. For each mode `package_tests` runs, in this order:

   | | Build | Selection | Variable |
   | --- | --- | --- | --- |
   | D1 | default | whole package | none |
   | D2 | D1's binary | `s3.test_cancel_leaves_nothing` | `S3_CANCEL_LEAKS=1` |
   | D3 | D1's binary | `s3.test_cancel_is_prompt` | `S3_CANCEL_ALONE=1` |
   | W1 | fixture | `s3.test_cancel_connect_wait`, `s3.test_connect_wait_without_signal` | `S3_CONNECT_WAIT=1` |
   | W2 | W1's binary | `s3.test_connect_wait_leaves_nothing` | `S3_CONNECT_WAIT=1` |
   | W3 | W1's binary | `s3.test_connect_wait_is_prompt` | `S3_CONNECT_WAIT=1` |

5. **Read the log.** Every name selected in W1 to W3 must be reported as successful, and its sample lines must be there. Exit 0 without them is not a pass. D1 to D3 and W1 to W3 are separate evidence, and neither group replaces the other.
6. **Controls** of section 8, each in its own scratch copy.

After a failure repeat only that command, and only after its cause is known. Report the time of the added build. If the task exceeds 5 minutes, measure it before changing anything.

## 7. What the gate still depends on

**Policy error, HTTP F2: fixed and pinned, not yet shown at S3 level.** On Darwin the lookup errors `Connection_Closed` and `Network_Unreachable` now give Connect / Dial (`net_dialer.odin:245-258`). Unknown errors and nonloopback peers stay Policy_Denied.

- Soko gets `Unavailable` for a lost peer, which it may repeat within its budget. R counts the raw result as "connect failed". That is a real-backlog result and no evidence for a pending connect.
- Policy_Denied still fails R and its control. After the fix it is a defect to explain. Soko adds no tolerance, retry or skip.
- D1 to D3 take 10 signalled Backlog samples for each mode (1 package, 4 leak, 5 prompt, more if a busy batch is measured again) and one control. None has been run with this pin.

**Open at the HTTP pin**, by its review: one complete default package run with generated traces, `test:http` as wired, the formal checks, TLS and consumer checks. W may be developed against the pin. Gate acceptance of the joined branch needs these too.

## 8. Acceptance

Nothing of W was run. The coordinator owns every build, run and verdict. Keep complete logs with exit codes.

**Unchanged:** all modes and their counts, effects, stages and file checks; 5 s client limits; 30 s and 4900 to 6500 ms for `Abort_Limit`; under 1 s for every other case; the median of five below 100 ms with its
21-sample controls, 5 ms busy rule, 500 ms pause and 20 s cutoff; equal descriptors (0 to 4095, sockets included) and threads after a warm-up and three rounds, within 1 s; fatal bad-memory tracking;
the second TLS dial. No sample is repeated because it failed.

**Negative controls of W.** Each variant must compile, end by itself and fail in the named test at the named assertion. A compile error, crash or timeout of the runner does not count, except where the table asks for a compile error.

| Change | Must fail |
| --- | --- |
| C1, `lim.cancel = nil` in `send_once` | Signalled sample: signal not in the request, waits above 10 ms, raw Timeout, over 1 s. Real backlog does **not** catch this when the kernel resets |
| No signal check inside the connect loop | Signalled sample: waits after `asked`, and over 1 s. The raw result is still Cancelled |
| Slice cap of 10 ms removed | Both cases, by wait length |
| Loop reads the signal only before every tenth wait | Signalled sample, by waits after `asked` |
| Signal requested in the hook before the call into HTTP | Signalled sample: no dispatch, no wait, no close |
| Wait function returns the real poll result | Signalled sample on this host: Connect instead of Cancelled |
| Hook calls `client_transport` instead of the entry point | Both cases: no dispatch counted |
| Entry point returns Cancelled / Dial without a signal | Control without a signal |
| Close in `connect_bounded` dropped or doubled | Close count, and the leak run for a dropped one |
| Listener closed after the fill | Signalled sample: the listener check. If the kernel refuses at once, the dispatch errno too |
| C8, 150 ms in `run_cancelled` | `test_connect_wait_is_prompt`, and the default prompt run |
| Define missing from the build of W1 | All four tests, by the guard |
| Variable missing from W1 to W3 | The same |
| `when` around the call into HTTP removed | The **default** build does not compile, because the name does not exist |
| One selector misspelled | The gate. If the runner exits 0, `check-soko-s3.py` must check that each selected name was reported successful, before W is accepted |
| Failed filler setup; failed worker start | Setup assertion, no transport entry, no signal, every descriptor closed |

C2 (`was_cut` returns false) is **not** caught by W. The raw result stays Cancelled and the next check in `run` ends the call with the same report. The completion case catches C2, as before.

**Negative controls of R**, required by its review and without a log so far: the old 50 ms timer with a hook that does not wait for `asked` and 60 ms before `ask` (2 attempts, 1 retry); 60 ms after `Returned` is published (must still **pass**);
forced Policy_Denied (case and control fail); a closed listener; accepted connections (phase is not Dial); failed filler setup; failed worker start; C8.

**Ownership.** The case frame owns the signal, records, client, view, listener and fillers, and joins the peer before it reads plain fields. Fields read by another thread before the join are atomic. The fixture record lives in the hook's frame through the
synchronous call. The request thread alone runs the hooks and the wait function. HTTP alone closes the request socket. The peer never touches it.

**Models and proofs.** No transition, expectation or proof changes. `http.qnt` has the cancel at the poll point, and `s3.qnt` has the cancel between exchanges. Neither covers time, sockets, threads or kernel readiness. This design claims no
new formal coverage, and a pass of W must not be reported as such.

**Documents at implementation.** `soko-connect-cancel.md` sections 1 and 8 and `odin/s3/tests.md` must say which case and which build prove what, and that C1 is caught by Connect wait, not by the real backlog.

**Adoption.** Noko reviews its provider error mapping, because a lost loopback connection changes from a policy error to a connect failure that may be repeated. No product build sets the define.

## 9. Findings of the review of `9144b1e`

| Finding | State |
| --- | --- |
| P1-1 HTTP backlog test without a verdict | Resolved by H. The test keeps its name, listener, fillers, five samples and 100 ms median on the pending seam. `test_full_backlog_kernel_verdict` has an exact result for each order |
| P1-2 close count past the connect loop | Resolved by H. Both close paths are counted, and the sum is one. The HTTP step is pinned together with F2 |
| P2-1 fallback between dial and sleep hook | Resolved by R for a published return. The rest is `R-P2-1` in section 4. W has no fallback timer |
| P2-2 any Connect called a reset | Resolved by R: neutral name, listener check, control for a closed listener |
| P2-3 default path and first limit not pinned | Resolved by H: 5 s limit, and exactly 100, 100 and 50 ms without a signal |
| P2-4 controls and builds of the fixture | HTTP's part is resolved by H. Soko's part is proposed in section 6: control without a signal, a form for both builds, a guard that fails |
| P2-5 evidence out of date | Resolved in sections 2 and 7 |

F1 to F5 of the review of `0270a83` stay answered: the cause in section 2, the policy error in section 7, the fillers and the Cancelled shape in section 4, and no Darwin snapshot is used.

Open: independent review of this text; implementation and review of W; all native runs and controls of R and W with this pin; the HTTP checks of section 7. The Odin forms of section 6.2 were not compiled.
