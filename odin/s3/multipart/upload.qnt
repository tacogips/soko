// Transition model of one bounded multipart upload controller (odin/s3, Ctl in
// multipart_plan.odin). It mirrors ctl_apply guard for guard and effect for
// effect, and ctl_safe through the independent predicate `safe`, which is written
// over the issued/acked/dead identity sets rather than the counters.
//
// Every post-state, starting with init (op = "init"), records the operation and
// all of its inputs (in_part, in_n, in_flag, in_flag2, in_res, in_cause) so
// replay/ can drive the real controller from the inputs alone and compare every
// observable after initialization and after each action. The machine state is
// one record `st`; its configuration fields (cfg_mode, known, size,
// needs_check, workers, create_only) are the initial inputs the replay hands to ctl_init.
//
// Capacities are small: MAXP = 3 parts, D = 2 bytes per part, RETRIES = 1 and
// a per-configuration number of send slots (`workers`): production uses one
// slot for Single and Probe uploads and min(concurrency, N) for known multipart
// files, so the model has PROBE1 (one slot, as production) next to PROBE (two
// slots, a superset kept for the fixed run tests) and two slots for files.
// TLC visits every state for these capacities.
//
// Check:  mise exec -- bin/raven verify odin/s3/multipart
module upload {
  pure val MAXP = 3
  pure val D = 2
  pure val W = 2
  pure val RETRIES = 1

  type State = {
    cfg_mode: str, // "single" | "multi" | "probe"
    mode: str,
    known: bool,
    size: int,
    needs_check: bool,
    workers: int,
    phase: str,
    session: str,
    authorized: bool,
    failed: bool,
    cause: str,
    effect: str,
    abort: str,
    cancelled: bool,
    eof_seen: bool,
    verified: bool,
    carry: bool,
    issued_set: Set[int],
    acked_set: Set[int],
    dead_set: Set[int],
    issued_n: int,
    acked_n: int,
    in_flight: int,
    bytes: int,
    attempts: int,
    req_retries: int,
    completes: int,
    aborts: int,
    part_tries: int -> int,
    create_only: bool,
    write: str, // "none" | "unknown" | "committed": what the committing requests may have done
    acked_bytes: int,
    lens: int -> int // length of each issued part, recorded when it is sent
  }

  type Cfg = { mode: str, known: bool, size: int, needs_check: bool, workers: int, create_only: bool }
  type Out = { ok: bool, s: State }

  pure val PROBE: Cfg = { mode: "probe", known: false, size: 0, needs_check: false, workers: 2, create_only: false }
  pure val PROBE1: Cfg = { mode: "probe", known: false, size: 0, needs_check: false, workers: 1, create_only: false }
  pure val SINGLE: Cfg = { mode: "single", known: true, size: 1, needs_check: false, workers: 1, create_only: false }
  pure val FILE3: Cfg = { mode: "multi", known: true, size: 3, needs_check: true, workers: 2, create_only: false }
  // The caller's memory cannot shrink or grow, so nothing is checked after the last part.
  pure val BYTES3: Cfg = { ...FILE3, needs_check: false }
  pure val FILE4: Cfg = { mode: "multi", known: true, size: 4, needs_check: true, workers: 2, create_only: false }
  pure val FILE5: Cfg = { mode: "multi", known: true, size: 5, needs_check: true, workers: 2, create_only: false }
  pure val ONLY1: Cfg = { ...SINGLE, create_only: true }
  pure val ONLY3: Cfg = { ...FILE3, create_only: true }
  pure val CONFIGS: Set[Cfg] = Set(PROBE, PROBE1, SINGLE, FILE3, BYTES3, FILE4, FILE5, ONLY1, ONLY3)

  pure val OPS = Set(
    "authorize", "probe", "begin_create", "create_result", "dispatch", "end_input",
    "source_check", "overflow", "part_ack", "part_retry", "part_fail", "local_fail",
    "cancel", "begin_complete", "complete_result", "single_result", "abort_result",
    "commit_local"
  )
  pure val RESULTS = Set("ok", "retryable", "rejected", "lost", "local")
  pure val CAUSES = Set("none", "invalid", "source_io", "source_changed", "limit", "exhausted", "local")

  var st: State
  var op: str
  var in_part: int
  var in_n: int
  var in_flag: bool
  var in_flag2: bool
  var in_res: str
  var in_cause: str

  // ------------------------------------------------------------ helpers

  pure def no(s: State): Out = { ok: false, s: s }
  pure def yes(s: State): Out = { ok: true, s: s }

  pure def terminal(s: State): bool = s.phase == "succeeded" or s.phase == "failed"

  pure def nparts(s: State): int = (s.size + D - 1) / D

  // Slots allocated by ctl_init: N for a known multipart, MAXP otherwise.
  pure def lenParts(s: State): int =
    if (s.known and s.cfg_mode == "multi") nparts(s) else MAXP

  // Length of part i of a known source (0 when i is outside the source).
  pure def partLen(s: State, i: int): int =
    if (i < 1 or (i - 1) * D >= s.size) 0
    else if (s.size - (i - 1) * D < D) s.size - (i - 1) * D
    else D

  pure def pIssued(s: State, i: int): bool =
    s.issued_set.contains(i) and not(s.acked_set.contains(i)) and not(s.dead_set.contains(i))

  // Leave a failed upload through draining, aborting or failed.
  pure def settle(s: State): State =
    if (s.in_flight > 0) { ...s, phase: "draining" }
    else if (s.session == "armed") { ...s, phase: "aborting" }
    else { ...s, phase: "failed" }

  // The first cause and effect win.
  pure def failWith(s: State, cause: str, effect: str): State =
    settle(if (s.failed) s else { ...s, failed: true, cause: cause, effect: effect })

  pure def startRequest(s: State): State = { ...s, attempts: 1, req_retries: 0 }

  // A cancellation seen during create is applied once the session is armed.
  pure def afterArm(s: State): State =
    if (s.cancelled) failWith(s, "cancelled", "none") else s

  // A create-only upload remembers every committing request that may have worked. Without
  // create_only a temporary error counts as "nothing happened".
  pure def noteWrite(s: State, res: str): State =
    if (not(s.create_only) or res == "rejected" or res == "local") s
    else if (res == "ok" or s.write == "committed") { ...s, write: "committed" }
    else { ...s, write: "unknown" }

  // The effect of a failure that would claim nothing by itself.
  pure def quiet(s: State): str = if (s.write == "unknown") "commit_unknown" else "none"

  // Create and single-put retry: cancelled stops, budget left retries, else exhausted.
  pure def retryOrFail(s: State): State =
    if (s.cancelled) failWith(s, "cancelled", quiet(s))
    else if (s.req_retries < RETRIES) { ...s, req_retries: s.req_retries + 1, attempts: s.attempts + 1 }
    else failWith(s, "exhausted", quiet(s))

  pure def ackPart(s: State, i: int): State = {
    ...s,
    acked_set: s.acked_set.union(Set(i)),
    acked_n: s.acked_n + 1,
    in_flight: s.in_flight - 1,
    acked_bytes: s.acked_bytes + s.lens.get(i)
  }

  pure def killPart(s: State, i: int): State = {
    ...s,
    dead_set: s.dead_set.union(Set(i)),
    in_flight: s.in_flight - 1
  }

  pure def orLocal(cause: str): str = if (cause == "none") "local" else cause

  // ------------------------------------------------------------ transitions

  pure def tAuthorize(s: State, ok: bool): Out =
    if (s.phase != "init") no(s)
    else if (ok) yes({ ...s, authorized: true, phase: "ready" })
    else yes({ ...s, failed: true, cause: "denied", phase: "failed" })

  pure def tProbe(s: State, eof: bool): Out =
    if (s.phase != "ready" or not(s.authorized) or s.mode == "multi") no(s)
    else if (eof) yes(startRequest({ ...s, mode: "single", phase: "single_put" }))
    else if (s.mode == "single") yes(failWith(s, "source_changed", "none"))
    else yes(startRequest({ ...s, carry: true, phase: "creating" }))

  pure def tBeginCreate(s: State): Out =
    if (s.phase != "ready" or not(s.authorized) or s.mode != "multi") no(s)
    else yes(startRequest({ ...s, phase: "creating" }))

  // cut: the caller's signal ended this request. Nothing was sent ("local"), or the outcome is
  // open ("lost"). It has no other result: a complete answer is not cut.
  pure def cutOk(res: str, cut: bool): bool = not(cut) or res == "local" or res == "lost"
  pure def heard(s: State, cut: bool): State = if (cut) { ...s, cancelled: true } else s
  pure def causeOf(cut: bool, otherwise: str): str = if (cut) "cancelled" else otherwise

  pure def tCreateResult(before: State, res: str, cut: bool): Out = {
    val s = heard(before, cut)
    if (s.phase != "creating" or not(cutOk(res, cut))) no(before)
    else if (res == "ok") yes(afterArm({ ...s, session: "armed", phase: "parts" }))
    else if (res == "retryable") yes(retryOrFail(s))
    else if (res == "rejected") yes(failWith(s, "rejected", "none"))
    else if (res == "local") yes(failWith(s, causeOf(cut, "local"), "none"))
    else yes(failWith({ ...s, session: "unknown" }, causeOf(cut, "ambiguous"), "session_unknown"))
  }

  pure def tDispatch(s: State, i: int, n: int, eof: bool, carryNext: bool): Out =
    if (s.phase != "parts" or s.failed or s.cancelled or s.session != "armed" or s.eof_seen) no(s)
    else if (i == 0 or i != s.issued_n + 1 or i > MAXP) no(s)
    else if (s.in_flight >= s.workers) no(s)
    else if (i > lenParts(s)) no(s)
    else if (n == 0 or n > D) no(s)
    else if (s.known and (n != partLen(s, i) or eof != (i == nparts(s)) or carryNext)) no(s)
    else if (not(s.known) and ((not(eof) and n != D) or (carryNext and (eof or not(s.carry))))) no(s)
    else yes({
      ...s,
      bytes: s.bytes + n,
      lens: s.lens.put(i, n),
      issued_set: s.issued_set.union(Set(i)),
      issued_n: i,
      in_flight: s.in_flight + 1,
      carry: if (carryNext) s.carry else false,
      eof_seen: if (eof) true else s.eof_seen,
      verified: if (eof) not(s.needs_check) else s.verified
    })

  pure def tEndInput(s: State): Out =
    if (s.phase != "parts" or s.failed or s.cancelled or s.eof_seen or s.carry or s.issued_n < 1) no(s)
    else yes({ ...s, eof_seen: true, verified: not(s.needs_check) })

  pure def tSourceCheck(s: State, ok: bool): Out =
    if (s.phase != "parts" or s.failed or not(s.eof_seen) or not(s.needs_check) or s.verified) no(s)
    else if (ok) yes({ ...s, verified: true })
    else yes(failWith(s, "source_changed", "none"))

  pure def tOverflow(s: State): Out =
    if (s.phase != "parts" or s.failed or s.eof_seen or s.issued_n != MAXP) no(s)
    else yes(failWith(s, "limit", "none"))

  pure def tPartAck(s: State, i: int): Out =
    if (s.phase != "parts" and s.phase != "draining") no(s)
    else if (i < 1 or i > lenParts(s) or not(pIssued(s, i))) no(s)
    else if (s.phase == "draining") yes(settle(ackPart(s, i)))
    else yes(ackPart(s, i))

  pure def tPartRetry(s: State, i: int): Out =
    if (s.phase != "parts" or s.failed or s.cancelled) no(s)
    else if (i < 1 or i > lenParts(s) or not(pIssued(s, i))) no(s)
    else if (s.part_tries.get(i) >= RETRIES) no(s)
    else yes({ ...s, part_tries: s.part_tries.put(i, s.part_tries.get(i) + 1) })

  pure def tPartFail(s: State, i: int, cause: str): Out =
    if (s.phase != "parts" and s.phase != "draining") no(s)
    else if (i < 1 or i > lenParts(s) or not(pIssued(s, i))) no(s)
    else yes(failWith(killPart(s, i), orLocal(cause), "none"))

  pure def tLocalFail(s: State, cause: str): Out =
    if (s.phase != "ready" and s.phase != "parts") no(s)
    else if (s.failed) no(s)
    else yes(failWith(s, orLocal(cause), "none"))

  // idle marks a cancellation observed while no exchange is pending (after a
  // retry backoff): the request stops before its next attempt. A plain cancel
  // during an exchange only records the flag. Repeating a cancel that changes
  // nothing is not a transition of the model (the controller merely tolerates
  // it), which keeps sampled traces from stuttering.
  pure def tCancel(s: State, idle: bool): Out =
    if (s.phase == "init") no(s)
    else if (idle and (s.phase == "creating" or s.phase == "single_put" or s.phase == "completing"))
      yes(failWith({ ...s, cancelled: true }, "cancelled", quiet(s)))
    else if (s.cancelled) no(s)
    else if (s.phase == "ready" or s.phase == "parts") yes(failWith({ ...s, cancelled: true }, "cancelled", "none"))
    else yes({ ...s, cancelled: true })

  // A proven commit whose local result could not be retained: disarm cleanup,
  // keep the commit, report a local failure.
  pure def tCommitLocal(s: State): Out =
    if (s.phase != "completing" and s.phase != "single_put") no(s)
    else yes({
      ...noteWrite(s, "ok"),
      failed: true,
      cause: "local",
      effect: "committed",
      session: if (s.phase == "completing") "disarmed" else s.session,
      phase: "failed"
    })

  pure def tBeginComplete(s: State): Out =
    if (s.phase != "parts" or s.failed or s.cancelled or s.session != "armed") no(s)
    else if (not(s.eof_seen) or not(s.verified) or s.in_flight != 0 or s.carry or s.issued_n < 1) no(s)
    else if (s.acked_n != s.issued_n or s.completes != 0) no(s)
    else yes(startRequest({ ...s, phase: "completing", completes: 1 }))

  pure def tCompleteResult(before: State, res: str, cut: bool): Out = {
    val s = noteWrite(heard(before, cut), res)
    if (s.phase != "completing" or not(cutOk(res, cut))) no(before)
    else if (res == "ok") yes({ ...s, phase: "succeeded", effect: "committed", session: "disarmed" })
    else if (res == "retryable" and s.cancelled) yes(failWith(s, "cancelled", quiet(s)))
    else if (res == "retryable" and s.req_retries < RETRIES)
      yes({ ...s, req_retries: s.req_retries + 1, attempts: s.attempts + 1, completes: s.completes + 1 })
    else if (res == "retryable") yes(failWith(s, "exhausted", quiet(s)))
    else if (res == "rejected") yes(failWith(s, "rejected", quiet(s)))
    else if (res == "local") yes(failWith(s, causeOf(cut, "local"), quiet(s)))
    else yes(failWith(s, causeOf(cut, "ambiguous"), "commit_unknown"))
  }

  pure def tSingleResult(before: State, res: str, cut: bool): Out = {
    val s = noteWrite(heard(before, cut), res)
    if (s.phase != "single_put" or not(cutOk(res, cut))) no(before)
    else if (res == "ok") yes({ ...s, phase: "succeeded", effect: "committed" })
    else if (res == "retryable") yes(retryOrFail(s))
    else if (res == "rejected") yes(failWith(s, "rejected", quiet(s)))
    else if (res == "local") yes(failWith(s, causeOf(cut, "local"), quiet(s)))
    else yes(failWith(s, causeOf(cut, "ambiguous"), "commit_unknown"))
  }

  pure def tAbortResult(s: State, res: str): Out =
    if (s.phase != "aborting") no(s)
    else yes({
      ...s,
      aborts: s.aborts + 1,
      abort: if (res == "ok") "succeeded" else if (res == "lost") "unknown" else "failed",
      session: "disarmed",
      phase: "failed"
    })

  pure def trans(s: State, o: str, i: int, n: int, flag: bool, flag2: bool, res: str, cause: str): Out =
    if (terminal(s)) no(s)
    else if (o == "authorize") tAuthorize(s, flag)
    else if (o == "probe") tProbe(s, flag)
    else if (o == "begin_create") tBeginCreate(s)
    else if (o == "create_result") tCreateResult(s, res, flag)
    else if (o == "dispatch") tDispatch(s, i, n, flag, flag2)
    else if (o == "end_input") tEndInput(s)
    else if (o == "source_check") tSourceCheck(s, flag)
    else if (o == "overflow") tOverflow(s)
    else if (o == "part_ack") tPartAck(s, i)
    else if (o == "part_retry") tPartRetry(s, i)
    else if (o == "part_fail") tPartFail(s, i, cause)
    else if (o == "local_fail") tLocalFail(s, cause)
    else if (o == "cancel") tCancel(s, flag)
    else if (o == "commit_local") tCommitLocal(s)
    else if (o == "begin_complete") tBeginComplete(s)
    else if (o == "complete_result") tCompleteResult(s, res, flag)
    else if (o == "single_result") tSingleResult(s, res, flag)
    else if (o == "abort_result") tAbortResult(s, res)
    else no(s)

  // ------------------------------------------------------------ actions

  pure def initState(c: Cfg): State = {
    cfg_mode: c.mode,
    mode: c.mode,
    known: c.known,
    size: c.size,
    needs_check: c.needs_check,
    workers: c.workers,
    phase: "init",
    session: "none",
    authorized: false,
    failed: false,
    cause: "none",
    effect: "none",
    abort: "unneeded",
    cancelled: false,
    eof_seen: false,
    verified: false,
    carry: false,
    issued_set: Set(),
    acked_set: Set(),
    dead_set: Set(),
    issued_n: 0,
    acked_n: 0,
    in_flight: 0,
    bytes: 0,
    attempts: 0,
    req_retries: 0,
    completes: 0,
    aborts: 0,
    part_tries: 1.to(MAXP).mapBy(i => 0),
    create_only: c.create_only,
    write: "none",
    acked_bytes: 0,
    lens: 1.to(MAXP).mapBy(i => 0)
  }

  action start(c: Cfg): bool = all {
    st' = initState(c),
    op' = "init",
    in_part' = 0,
    in_n' = 0,
    in_flag' = false,
    in_flag2' = false,
    in_res' = "ok",
    in_cause' = "none"
  }

  action init = {
    nondet c = CONFIGS.oneOf()
    start(c)
  }

  action advance(o: str, i: int, n: int, flag: bool, flag2: bool, res: str, cause: str): bool = all {
    trans(st, o, i, n, flag, flag2, res, cause).ok,
    st' = trans(st, o, i, n, flag, flag2, res, cause).s,
    op' = o,
    in_part' = i,
    in_n' = n,
    in_flag' = flag,
    in_flag2' = flag2,
    in_res' = res,
    in_cause' = cause
  }

  // One branch per operation, each drawing only the inputs that operation
  // reads. A flat draw of all seven inputs (28,560 tuples, almost all of them
  // disabled) made random sampling slow and shallow.
  pure val BOOLS = Set(false, true)

  action stepAuthorize = {
    nondet ok = BOOLS.oneOf()
    advance("authorize", 0, 0, ok, false, "ok", "none")
  }
  action stepProbe = {
    nondet eof = BOOLS.oneOf()
    advance("probe", 0, 0, eof, false, "ok", "none")
  }
  action stepCut(o: str): bool = {
    nondet res = Set("lost", "local").oneOf()
    advance(o, 0, 0, true, false, res, "none")
  }
  action stepDispatch = {
    nondet i = 1.to(MAXP).oneOf()
    nondet n = 1.to(D).oneOf()
    nondet eof = BOOLS.oneOf()
    nondet carryNext = BOOLS.oneOf()
    advance("dispatch", i, n, eof, carryNext, "ok", "none")
  }
  action stepSourceCheck = {
    nondet ok = BOOLS.oneOf()
    advance("source_check", 0, 0, ok, false, "ok", "none")
  }
  action stepPart(o: str): bool = {
    nondet i = 1.to(MAXP).oneOf()
    advance(o, i, 0, false, false, "ok", "none")
  }
  action stepPartFail = {
    nondet i = 1.to(MAXP).oneOf()
    nondet cause = CAUSES.oneOf()
    advance("part_fail", i, 0, false, false, "ok", cause)
  }
  action stepLocalFail = {
    nondet cause = CAUSES.oneOf()
    advance("local_fail", 0, 0, false, false, "ok", cause)
  }
  action stepCancel = {
    nondet idle = BOOLS.oneOf()
    advance("cancel", 0, 0, idle, false, "ok", "none")
  }
  action stepResult(o: str): bool = {
    nondet res = RESULTS.oneOf()
    advance(o, 0, 0, false, false, res, "none")
  }
  action stepPlain(o: str): bool = advance(o, 0, 0, false, false, "ok", "none")

  action step = any {
    stepAuthorize,
    stepProbe,
    stepPlain("begin_create"),
    stepResult("create_result"),
    stepCut("create_result"),
    stepCut("complete_result"),
    stepCut("single_result"),
    stepDispatch,
    stepPlain("end_input"),
    stepSourceCheck,
    stepPlain("overflow"),
    stepPart("part_ack"),
    stepPart("part_retry"),
    stepPartFail,
    stepLocalFail,
    stepCancel,
    stepPlain("begin_complete"),
    stepResult("complete_result"),
    stepResult("single_result"),
    stepResult("abort_result"),
    stepPlain("commit_local")
  }

  // ------------------------------------------------------------ safety

  // Written from the invariants, not from the guards. Each line is broken by at
  // least one wrong run at the end of this file.
  pure def identities(s: State): bool = and {
    s.issued_set == 1.to(s.issued_n),
    s.issued_n <= MAXP,
    s.acked_set.subseteq(s.issued_set),
    s.dead_set.subseteq(s.issued_set),
    s.acked_set.intersect(s.dead_set) == Set(),
    s.in_flight == size(s.issued_set.exclude(s.acked_set).exclude(s.dead_set)),
    s.acked_n == size(s.acked_set),
    s.in_flight <= s.workers,
    s.bytes <= s.issued_n * D
  }

  pure def budgets(s: State): bool = and {
    1.to(MAXP).forall(i => s.part_tries.get(i) <= RETRIES),
    s.req_retries <= RETRIES,
    s.attempts <= RETRIES + 1,
    s.completes <= RETRIES + 1,
    s.aborts <= 1
  }

  // Authorization precedes any activity.
  pure def permission(s: State): bool = and {
    s.phase == "init" or s.authorized or (s.phase == "failed" and s.cause == "denied"),
    s.authorized or (s.issued_n == 0 and s.session == "none" and s.bytes == 0)
  }

  // An open session or a live part always has somebody who ends it.
  pure def ownership(s: State): bool = and {
    s.session != "armed" or s.phase == "parts" or s.phase == "completing" or s.phase == "draining" or s.phase == "aborting",
    not(terminal(s)) or s.in_flight == 0,
    s.phase != "aborting" or (s.in_flight == 0 and s.session == "armed" and s.failed),
    s.phase != "draining" or (s.in_flight > 0 and s.failed),
    s.session != "unknown" or s.effect == "session_unknown",
    s.effect != "session_unknown" or (s.session == "unknown" and s.failed)
  }

  pure def evidence(s: State): bool = and {
    s.completes == 0 or (s.eof_seen and s.verified),
    s.completes == 0 or (s.issued_n >= 1 and s.acked_n == s.issued_n),
    s.phase != "completing" or (not(s.failed) and s.in_flight == 0 and s.session == "armed")
  }

  // A proven commit never meets cleanup. It is a failure only as the terminal
  // local failure after the commit.
  pure def outcome(s: State): bool = and {
    s.phase != "succeeded" or (not(s.failed) and s.effect == "committed"),
    s.effect != "committed" or terminal(s),
    s.effect != "committed" or (if (s.completes > 0) s.session == "disarmed" else s.session == "none"),
    s.effect != "committed" or not(s.failed) or s.cause == "local",
    s.effect != "committed" or s.aborts == 0,
    s.effect != "commit_unknown" or s.failed,
    s.phase != "failed" or s.failed,
    not(s.failed) or s.cause != "none",
    s.abort == "unneeded" or (s.failed and s.aborts == 1),
    s.failed or not(s.cancelled) or s.phase == "completing" or s.phase == "single_put" or
      s.phase == "creating" or s.phase == "succeeded"
  }

  // A request that may have made the object is never reported as "nothing happened", and
  // progress counts each acknowledged byte once.
  pure def writing(s: State): bool = and {
    s.create_only or s.write == "none",
    not(s.failed and s.write == "unknown") or s.effect != "none",
    s.acked_bytes <= s.bytes,
    s.acked_n != s.issued_n or s.acked_bytes == s.bytes
  }

  pure def isSafe(s: State): bool = and {
    identities(s), budgets(s), permission(s), ownership(s), evidence(s), outcome(s), writing(s)
  }

  // A request that the signal ended is the last one but for the abort: it is never repeated, never a
  // success, and its effect is what may have been sent. Read from the recorded inputs, so it does not
  // trust the transition.
  val cut_is_final = {
    val cut = in_flag and Set("create_result", "complete_result", "single_result").contains(op)
    not(cut) or and {
      st.failed, st.cancelled, st.cause == "cancelled",
      st.phase == (if (op == "complete_result") "aborting" else "failed"),
      in_res == "lost" implies st.effect == (if (op == "create_result") "session_unknown" else "commit_unknown"),
      (in_res == "local" and st.write != "unknown") implies st.effect == "none",
    }
  }

  // An upload that ends without success has closed its session with one abort.
  val session_is_closed = st.phase == "failed" and st.session == "disarmed" and st.effect != "committed" implies st.aborts == 1

  val safe = isSafe(st) and cut_is_final and session_is_closed

  // ------------------------------------------------------------ run helpers

  action authz(ok: bool): bool = advance("authorize", 0, 0, ok, false, "ok", "none")
  action probe(eof: bool): bool = advance("probe", 0, 0, eof, false, "ok", "none")
  action plain(o: str): bool = advance(o, 0, 0, false, false, "ok", "none")
  action resu(o: str, r: str): bool = advance(o, 0, 0, false, false, r, "none")
  action disp(i: int, n: int, eof: bool, carryNext: bool): bool = advance("dispatch", i, n, eof, carryNext, "ok", "none")
  action part(o: str, i: int): bool = advance(o, i, 0, false, false, "ok", "none")
  action pfail(i: int, cause: str): bool = advance("part_fail", i, 0, false, false, "ok", cause)
  action check(ok: bool): bool = advance("source_check", 0, 0, ok, false, "ok", "none")

  // Known empty-or-small file within the threshold: one PUT.
  run single_run =
    start(SINGLE)
      .then(authz(true)).then(probe(true)).then(resu("single_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.effect == "committed" and st.aborts == 0)

  // T == D: the probe byte is carried from part 1 into part 2 and EOF follows it.
  run carry_run =
    start(PROBE)
      .then(authz(true)).then(probe(false)).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, true)).then(disp(2, 2, true, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(plain("begin_complete")).then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.bytes == 4 and not(st.carry))

  // Replies arrive in reverse order; completion needs every acknowledgement.
  run reverse_run =
    start(FILE5)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 2, false, false))
      .then(part("part_ack", 2)).then(part("part_ack", 1))
      .then(disp(3, 1, true, false)).then(part("part_ack", 3))
      .then(check(true)).then(plain("begin_complete")).then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.acked_set == Set(1, 2, 3))

  // An upload of bytes completes without a check of its source, also after answers in reverse order.
  run bytes_run =
    start(BYTES3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 1))
      .then(plain("begin_complete")).then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.verified and st.acked_set == Set(1, 2))

  // Exactly MAXP full parts with EOF evidence succeed; no part MAXP + 1.
  run cap_run =
    start(PROBE)
      .then(authz(true)).then(probe(false)).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 2, false, false))
      .then(part("part_ack", 1)).then(disp(3, 2, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 3))
      .then(plain("begin_complete")).then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and size(st.issued_set) == MAXP)

  // More input after MAXP full parts: limit, abort, no fourth part.
  run overflow_run =
    start(PROBE)
      .then(authz(true)).then(probe(false)).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 2, false, false))
      .then(part("part_ack", 1)).then(disp(3, 2, false, false))
      .then(part("part_ack", 2)).then(part("part_ack", 3))
      .then(plain("overflow")).then(resu("abort_result", "ok"))
      .expect(safe and st.phase == "failed" and st.cause == "limit" and st.abort == "succeeded" and
              size(st.issued_set) == MAXP and st.completes == 0)

  // Denied authorization: nothing is read or sent.
  run denied_run =
    start(PROBE)
      .then(authz(false))
      .expect(safe and st.phase == "failed" and st.cause == "denied" and st.issued_n == 0 and st.session == "none")

  // The source changed under the handle: no completion, one abort.
  run changed_run =
    start(FILE5)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 2, false, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(disp(3, 1, true, false)).then(part("part_ack", 3))
      .then(check(false)).then(resu("abort_result", "ok"))
      .expect(safe and st.phase == "failed" and st.cause == "source_changed" and st.completes == 0 and
              st.abort == "succeeded")

  // One retry for create, one for a part and one for completion, then success.
  run retry_run =
    start(FILE5)
      .then(authz(true)).then(plain("begin_create"))
      .then(resu("create_result", "retryable")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(part("part_retry", 1)).then(part("part_ack", 1))
      .then(disp(2, 2, false, false)).then(disp(3, 1, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 3))
      .then(check(true)).then(plain("begin_complete"))
      .then(resu("complete_result", "retryable")).then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.completes == 2 and st.part_tries.get(1) == 1 and
              st.req_retries == 1)

  // The part retry budget is spent; the next failure is final and aborts.
  run exhausted_run =
    start(FILE5)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(part("part_retry", 1))
      .then(pfail(1, "exhausted")).then(resu("abort_result", "ok"))
      .expect(safe and st.phase == "failed" and st.cause == "exhausted" and st.part_tries.get(1) == RETRIES and
              st.abort == "succeeded" and st.dead_set == Set(1))

  // Cancellation with a live part drains first, then aborts.
  run cancel_run =
    start(FILE5)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(plain("cancel"))
      .then(part("part_ack", 1)).then(resu("abort_result", "ok"))
      .expect(safe and st.phase == "failed" and st.cause == "cancelled" and st.cancelled and
              st.abort == "succeeded" and st.completes == 0)

  // A lost create may hold a session without an id: unknown effect, no abort.
  run lost_create_run =
    start(FILE5)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "lost"))
      .expect(safe and st.phase == "failed" and st.effect == "session_unknown" and st.session == "unknown" and
              st.abort == "unneeded")

  // A lost completion cannot be proven either way; cleanup is still attempted.
  run lost_complete_run =
    start(FILE3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(check(true)).then(plain("begin_complete")).then(resu("complete_result", "lost"))
      .then(resu("abort_result", "ok"))
      .expect(safe and st.phase == "failed" and st.effect == "commit_unknown" and st.cause == "ambiguous" and
              st.abort == "succeeded")

  // A rejected completion followed by a failed abort reports cleanup failure.
  run abort_failed_run =
    start(FILE3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(check(true)).then(plain("begin_complete")).then(resu("complete_result", "rejected"))
      .then(resu("abort_result", "rejected"))
      .expect(safe and st.phase == "failed" and st.cause == "rejected" and st.abort == "failed" and
              st.effect == "none" and st.aborts == 1)

  // ---- round 2 additions (the runs above are unchanged)

  action idleCancel = advance("cancel", 0, 0, true, false, "ok", "none")

  // A proven commit whose local tag cannot be retained: committed, local
  // failure, session disarmed, no abort and no rollback claim.
  run commit_local_run =
    start(FILE3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(check(true)).then(plain("begin_complete")).then(plain("commit_local"))
      .expect(safe and st.phase == "failed" and st.effect == "committed" and st.cause == "local" and
              st.session == "disarmed" and st.abort == "unneeded" and st.aborts == 0 and st.failed)

  // The same for a single PUT.
  run commit_local_single_run =
    start(SINGLE)
      .then(authz(true)).then(probe(true)).then(plain("commit_local"))
      .expect(safe and st.phase == "failed" and st.effect == "committed" and st.cause == "local" and
              st.session == "none" and st.aborts == 0)

  // A cancellation seen during a create backoff stops before the next attempt.
  run idle_cancel_create_run =
    start(FILE5)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "retryable"))
      .then(idleCancel)
      .expect(safe and st.phase == "failed" and st.cause == "cancelled" and st.session == "none" and
              st.abort == "unneeded" and st.req_retries == 1)

  // Likewise for a single PUT backoff.
  run idle_cancel_single_run =
    start(SINGLE)
      .then(authz(true)).then(probe(true)).then(resu("single_result", "retryable"))
      .then(idleCancel)
      .expect(safe and st.phase == "failed" and st.cause == "cancelled" and st.effect == "none")

  // A cancellation seen during a completion backoff: the rejection was
  // definitive, so nothing is committed; stop and clean up.
  run idle_cancel_complete_run =
    start(FILE3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(check(true)).then(plain("begin_complete")).then(resu("complete_result", "retryable"))
      .then(idleCancel).then(resu("abort_result", "ok"))
      .expect(safe and st.phase == "failed" and st.cause == "cancelled" and st.completes == 2 and
              st.abort == "succeeded" and st.effect == "none")

  // A cancellation recorded while a completion was pending does not start a new
  // attempt after a definitive retryable rejection.
  run cancel_retryable_complete_run =
    start(FILE3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(check(true)).then(plain("begin_complete")).then(plain("cancel"))
      .then(resu("complete_result", "retryable")).then(resu("abort_result", "ok"))
      .expect(safe and st.phase == "failed" and st.cause == "cancelled" and st.completes == 1 and
              st.abort == "succeeded")

  // ... but a proven commit wins over that cancellation.
  run cancel_commit_wins_run =
    start(FILE3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(check(true)).then(plain("begin_complete")).then(plain("cancel"))
      .then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.effect == "committed" and st.cancelled and not(st.failed))

  // Production Probe uploads use one slot: replies are awaited between parts.
  run serial_probe_run =
    start(PROBE1)
      .then(authz(true)).then(probe(false)).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, true)).then(part("part_ack", 1))
      .then(disp(2, 2, true, false)).then(part("part_ack", 2))
      .then(plain("begin_complete")).then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.workers == 1 and st.bytes == 4)

  // ---- runs for the operations and causes that no run above reaches

  action localFail(cause: str): bool = advance("local_fail", 0, 0, false, false, "ok", cause)

  // The end of the input is found by an empty read, after a full part.
  run end_input_run =
    start(PROBE)
      .then(authz(true)).then(probe(false)).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(part("part_ack", 1)).then(plain("end_input"))
      .then(plain("begin_complete")).then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.bytes == 2 and st.issued_n == 1)

  // A failed read with a live part, which then fails too: the first cause stays.
  // The reply of the abort is lost.
  run read_failed_run =
    start(FILE5)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(localFail("source_io"))
      .then(pfail(1, "exhausted")).then(resu("abort_result", "lost"))
      .expect(safe and st.phase == "failed" and st.cause == "source_io" and st.abort == "unknown" and
              st.aborts == 1 and st.dead_set == Set(1))

  // The reader broke its contract before anything was sent: nothing to clean up.
  run bad_reader_run =
    start(PROBE)
      .then(authz(true)).then(localFail("invalid"))
      .expect(safe and st.phase == "failed" and st.cause == "invalid" and st.session == "none" and
              st.abort == "unneeded")

  // ---- create-only uploads

  // Somebody else's object refuses the completion: nothing was made here.
  run only_exists_run =
    start(ONLY3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 1))
      .then(check(true)).then(plain("begin_complete"))
      .then(resu("complete_result", "rejected")).then(resu("abort_result", "ok"))
      .expect(safe and st.phase == "failed" and st.cause == "rejected" and st.effect == "none" and
              st.abort == "succeeded" and st.acked_bytes == 3)

  // The first completion may have worked, so the refusal of the second is in doubt.
  run only_own_run =
    start(ONLY3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 1))
      .then(check(true)).then(plain("begin_complete"))
      .then(resu("complete_result", "retryable")).then(resu("complete_result", "rejected"))
      .then(resu("abort_result", "rejected"))
      .expect(safe and st.cause == "rejected" and st.effect == "commit_unknown" and st.abort == "failed")

  run only_spent_run =
    start(ONLY3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 1))
      .then(check(true)).then(plain("begin_complete"))
      .then(resu("complete_result", "retryable")).then(resu("complete_result", "retryable"))
      .then(resu("abort_result", "ok"))
      .expect(safe and st.cause == "exhausted" and st.effect == "commit_unknown" and st.completes == 2)

  run only_cancel_run =
    start(ONLY3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 1))
      .then(check(true)).then(plain("begin_complete"))
      .then(resu("complete_result", "retryable")).then(idleCancel).then(resu("abort_result", "ok"))
      .expect(safe and st.cause == "cancelled" and st.effect == "commit_unknown")

  // The second attempt never left the client, but the first may have worked.
  run only_single_run =
    start(ONLY1)
      .then(authz(true)).then(probe(true))
      .then(resu("single_result", "retryable")).then(resu("single_result", "local"))
      .expect(safe and st.phase == "failed" and st.cause == "local" and st.effect == "commit_unknown")

  run only_made_run =
    start(ONLY3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 1))
      .then(check(true)).then(plain("begin_complete"))
      .then(resu("complete_result", "retryable")).then(resu("complete_result", "ok"))
      .expect(safe and st.phase == "succeeded" and st.effect == "committed" and st.write == "committed")

  // ---- the signal ends a request

  action cut(o: str, r: str): bool = advance(o, 0, 0, true, false, r, "none")

  run cut_create_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(cut("create_result", "lost"))
    .expect(safe and st.cause == "cancelled" and st.effect == "session_unknown" and st.aborts == 0)

  run cut_create_unsent_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(cut("create_result", "local"))
    .expect(safe and st.cause == "cancelled" and st.effect == "none" and st.session == "none")

  // The answer of the completion is lost: the effect is as open as without a signal, and the abort is sent.
  run cut_complete_run =
    start(FILE3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 1)).then(part("part_ack", 2))
      .then(check(true)).then(plain("begin_complete")).then(cut("complete_result", "lost"))
      .then(resu("abort_result", "ok"))
      .expect(safe and st.cause == "cancelled" and st.effect == "commit_unknown" and st.completes == 1 and st.abort == "succeeded")

  // Nothing of the second completion was sent, but the first may have worked.
  run cut_complete_unsent_run =
    start(ONLY3)
      .then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
      .then(disp(1, 2, false, false)).then(disp(2, 1, true, false))
      .then(part("part_ack", 2)).then(part("part_ack", 1))
      .then(check(true)).then(plain("begin_complete"))
      .then(resu("complete_result", "retryable")).then(cut("complete_result", "local")).then(resu("abort_result", "ok"))
      .expect(safe and st.cause == "cancelled" and st.effect == "commit_unknown" and st.completes == 2)

  run cut_single_run = start(SINGLE).then(authz(true)).then(probe(true)).then(cut("single_result", "lost"))
    .expect(safe and st.phase == "failed" and st.cause == "cancelled" and st.effect == "commit_unknown")

  // ------------------------------------------------------------ wrong rules

  // One wrong step after right ones; each breaks one line of the named group.
  action bent(s: State): bool = all {
    st' = s, op' = "bent", in_part' = 0, in_n' = 0, in_flag' = false, in_flag2' = false, in_res' = "ok", in_cause' = "none"
  }

  run wrong_gap_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false))
    .then(bent({ ...st, issued_set: Set(1, 3), issued_n: 3, in_flight: 2 })).expect(not(identities(st)))
  run wrong_fourth_part_run = start(PROBE).then(authz(true)).then(probe(false)).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(part("part_ack", 1)).then(disp(2, 2, false, false)).then(part("part_ack", 2))
    .then(disp(3, 2, false, false)).then(part("part_ack", 3))
    .then(bent({ ...st, issued_set: 1.to(4), issued_n: 4, in_flight: 1 })).expect(not(identities(st)))
  run wrong_ack_unsent_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false))
    .then(bent({ ...st, acked_set: Set(2), acked_n: 1 })).expect(not(identities(st)))
  run wrong_fail_unsent_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false))
    .then(bent({ ...st, dead_set: Set(2) })).expect(not(identities(st)))
  run wrong_ack_and_fail_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(part("part_ack", 1))
    .then(bent({ ...st, dead_set: Set(1) })).expect(not(identities(st)))
  run wrong_slot_kept_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false))
    .then(bent({ ...st, acked_set: Set(1), acked_n: 1 })).expect(not(identities(st)))
  run wrong_ack_twice_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(part("part_ack", 1))
    .then(bent({ ...st, acked_n: 2 })).expect(not(identities(st)))
  run wrong_window_run = start(PROBE1).then(authz(true)).then(probe(false)).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false))
    .then(bent({ ...st, issued_set: Set(1, 2), issued_n: 2, in_flight: 2, bytes: 4 })).expect(not(identities(st)))
  run wrong_long_part_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(bent({ ...st, issued_set: Set(1), issued_n: 1, in_flight: 1, bytes: 3 })).expect(not(identities(st)))
  run wrong_part_retries_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(part("part_retry", 1))
    .then(bent({ ...st, part_tries: st.part_tries.put(1, 2) })).expect(not(budgets(st)))
  run wrong_create_retries_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "retryable"))
    .then(bent({ ...st, req_retries: 2 })).expect(not(budgets(st)))
  run wrong_extra_send_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "retryable"))
    .then(bent({ ...st, attempts: 3 })).expect(not(budgets(st)))
  run wrong_complete_retries_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(part("part_ack", 2))
    .then(check(true)).then(plain("begin_complete")).then(resu("complete_result", "retryable"))
    .then(bent({ ...st, completes: 3 })).expect(not(budgets(st)))
  run wrong_abort_twice_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok")).then(plain("cancel")).then(resu("abort_result", "lost"))
    .then(bent({ ...st, aborts: 2 })).expect(not(budgets(st)))
  run wrong_denied_goes_on_run = start(FILE5)
    .then(bent({ ...st, phase: "ready" })).expect(not(permission(st)))
  run wrong_denied_reads_run = start(PROBE).then(authz(false))
    .then(bent({ ...st, bytes: 1 })).expect(not(permission(st)))
  run wrong_no_abort_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok")).then(plain("cancel"))
    .then(bent({ ...st, phase: "failed" })).expect(not(ownership(st)))
  run wrong_no_drain_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false))
    .then(bent({ ...st, failed: true, cause: "cancelled", session: "disarmed", phase: "failed" })).expect(not(ownership(st)))
  run wrong_abort_early_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false))
    .then(bent({ ...st, failed: true, cause: "cancelled", phase: "aborting" })).expect(not(ownership(st)))
  run wrong_drain_forever_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(plain("cancel"))
    .then(bent({ ...st, acked_set: Set(1), acked_n: 1, in_flight: 0 })).expect(not(ownership(st)))
  run wrong_lost_create_hidden_run = start(FILE5).then(authz(true)).then(plain("begin_create"))
    .then(bent({ ...st, session: "unknown", failed: true, cause: "ambiguous", phase: "failed" })).expect(not(ownership(st)))
  run wrong_lost_create_invented_run = start(FILE5).then(authz(true)).then(plain("begin_create"))
    .then(bent({ ...st, effect: "session_unknown", failed: true, cause: "rejected", phase: "failed" })).expect(not(ownership(st)))
  run wrong_unchecked_source_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(part("part_ack", 2))
    .then(bent({ ...st, phase: "completing", completes: 1 })).expect(not(evidence(st)))
  run wrong_missing_ack_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(check(true))
    .then(bent({ ...st, phase: "parts", completes: 1 })).expect(not(evidence(st)))
  run wrong_complete_unarmed_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(part("part_ack", 2))
    .then(check(true)).then(plain("begin_complete"))
    .then(bent({ ...st, session: "disarmed" })).expect(not(evidence(st)))
  run wrong_empty_success_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(part("part_ack", 2))
    .then(check(true)).then(plain("begin_complete"))
    .then(bent({ ...st, phase: "succeeded", session: "disarmed" })).expect(not(outcome(st)))
  run wrong_commit_goes_on_run = start(SINGLE).then(authz(true)).then(probe(true))
    .then(bent({ ...st, effect: "committed" })).expect(not(outcome(st)))
  run wrong_commit_unowned_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(part("part_ack", 2))
    .then(check(true)).then(plain("begin_complete"))
    .then(bent({ ...st, phase: "succeeded", effect: "committed" })).expect(not(outcome(st)))
  run wrong_commit_rejected_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(part("part_ack", 2))
    .then(check(true)).then(plain("begin_complete")).then(plain("commit_local"))
    .then(bent({ ...st, cause: "rejected" })).expect(not(outcome(st)))
  run wrong_commit_aborted_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(part("part_ack", 2))
    .then(check(true)).then(plain("begin_complete")).then(plain("commit_local"))
    .then(bent({ ...st, aborts: 1 })).expect(not(outcome(st)))
  run wrong_doubt_hidden_run = start(FILE3).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 1, true, false)).then(part("part_ack", 1)).then(part("part_ack", 2))
    .then(check(true)).then(plain("begin_complete"))
    .then(bent({ ...st, effect: "commit_unknown" })).expect(not(outcome(st)))
  run wrong_quiet_end_run = start(SINGLE).then(authz(true)).then(probe(true))
    .then(bent({ ...st, phase: "failed" })).expect(not(outcome(st)))
  run wrong_no_cause_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(bent({ ...st, failed: true, phase: "aborting" })).expect(not(outcome(st)))
  run wrong_abort_uncounted_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok")).then(plain("cancel"))
    .then(bent({ ...st, abort: "succeeded", session: "disarmed", phase: "failed" })).expect(not(outcome(st)))
  run wrong_cancel_ignored_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(bent({ ...st, cancelled: true })).expect(not(outcome(st)))
  run wrong_write_uninvited_run = start(SINGLE).then(authz(true)).then(probe(true)).then(resu("single_result", "retryable"))
    .then(bent({ ...st, write: "unknown" })).expect(not(writing(st)))
  run wrong_write_hidden_run = start(ONLY1).then(authz(true)).then(probe(true)).then(resu("single_result", "retryable"))
    .then(bent({ ...st, failed: true, cause: "rejected", phase: "failed" })).expect(not(writing(st)))
  run wrong_acked_twice_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(disp(2, 2, false, false)).then(part("part_ack", 1))
    .then(bent({ ...st, acked_bytes: 5 })).expect(not(writing(st)))
  run wrong_acked_forgotten_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(disp(1, 2, false, false)).then(part("part_ack", 1))
    .then(bent({ ...st, acked_bytes: 0 })).expect(not(writing(st)))

  // A signal ends a request; `bentCut` keeps the input and bends the outcome.
  action bentCut(o: str, r: str, s: State): bool = all {
    st' = s, op' = o, in_part' = 0, in_n' = 0, in_flag' = true, in_flag2' = false, in_res' = r, in_cause' = "none"
  }
  run wrong_cut_repeats_run = start(SINGLE).then(authz(true)).then(probe(true))
    .then(bentCut("single_result", "lost", { ...st, req_retries: 1, attempts: 2 })).expect(isSafe(st) and not(cut_is_final))
  run wrong_cut_claims_nothing_run = start(SINGLE).then(authz(true)).then(probe(true))
    .then(bentCut("single_result", "lost", { ...st, failed: true, cancelled: true, cause: "cancelled", phase: "failed" }))
    .expect(isSafe(st) and not(cut_is_final))
  run wrong_cut_skips_abort_run = start(FILE5).then(authz(true)).then(plain("begin_create")).then(resu("create_result", "ok"))
    .then(bent({ ...st, failed: true, cancelled: true, cause: "cancelled", phase: "failed", session: "disarmed" }))
    .expect(isSafe(st) and not(session_is_closed))
}
