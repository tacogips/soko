// Transition model of one S3 client request sequence for Bukko (odin/s3).
//
// It mirrors machine.odin (m_step / m_safe) action for action. One state
// record plus the last operation and its inputs; every post-state, starting
// with init, records `lastOp` and the inputs so traces can be replayed against
// the pure Odin transitions.
//
// Kinds: "bytes" (one exchange), "file" (staged download) and "list"
// (pagination). Bounds are small so exhaustion, cycles and retries are all
// reachable: PAGES = 3, RETRIES = 1, cursor ids 1..2 (0 means a missing token).
//
// Covered: validation, capability authorization, signing, exchange, head
// acceptance, body completion, page advance, retry, stage cleanup, promotion and
// terminal outcomes. Not covered: lexical correctness, TLS, OS timing, memory
// safety. Cryptographic digests are opaque (`freshSig` only records that a new
// head was signed for the next send).
//
// Check:   quint typecheck odin/s3/specs/s3.qnt
//          quint run odin/s3/specs/s3.qnt --invariant=safe --seed=42 --max-samples=1000 --max-steps=80
// Witnesses (each of these invariants is expected to be VIOLATED, proving the
// outcome is reachable): neverPublished, neverExhausted, neverRejected,
// neverCycle, neverOrphaned, neverListSuccess, neverBytesSuccess, neverDenied.
module s3 {
  pure val PAGES = 3
  pure val RETRIES = 1
  pure val TOKENS = 2

  type State = {
    kind: str,
    phase: str,
    outcome: str,
    signedMode: bool,
    authorized: bool,
    freshSig: bool,
    exchanges: int,
    retriesLeft: int,
    pagesUsed: int,
    history: List[int],
    accepted: bool,
    wrote: bool,
    countOk: bool,
    closed: bool,
    published: bool,
    stage: str,
    cleanupFailed: bool,
    completeList: bool,
    pendingRetry: bool
  }

  var st: State
  var lastOp: str
  var lastTok: int
  var lastTr: bool

  pure def initState(k: str): State = {
    kind: k,
    phase: "init",
    outcome: "pending",
    signedMode: true,
    authorized: false,
    freshSig: false,
    exchanges: 0,
    retriesLeft: RETRIES,
    pagesUsed: 0,
    history: [],
    accepted: false,
    wrote: false,
    countOk: false,
    closed: false,
    published: false,
    stage: "none",
    cleanupFailed: false,
    completeList: false,
    pendingRetry: false
  }

  pure def leaveCleanup(s: State): State =
    if (s.pendingRetry) { ...s, pendingRetry: false, phase: "authorized" }
    else { ...s, phase: "failed" }

  // Record the cause and discard an owned stage. Without a stage the next phase
  // is immediate; otherwise `cleanup` waits for an unlink result.
  pure def enterCleanup(s: State, out: str, retry: bool): State = {
    val r = {
      ...s,
      accepted: false,
      wrote: false,
      countOk: false,
      outcome: if (retry) s.outcome else out,
      pendingRetry: retry
    }
    if (s.stage == "owned") { ...r, phase: "cleanup" } else leaveCleanup(r)
  }

  // Retryable failure of one exchange: replay while the budget allows,
  // otherwise report exhaustion. The failed sink is discarded either way.
  pure def failAttempt(s: State): State =
    if (s.retriesLeft > 0) enterCleanup({ ...s, retriesLeft: s.retriesLeft - 1 }, "pending", true)
    else enterCleanup(s, "exhausted", false)

  pure def seen(l: List[int], tok: int): bool = l.foldl(false, (acc, x) => acc or x == tok)

  pure def pageAccept(s: State, tok: int, tr: bool): State = {
    val s1 = { ...s, pagesUsed: s.pagesUsed + 1 }
    if (not(tr)) { ...s1, phase: "done", outcome: "success", completeList: true }
    else if (tok == 0) enterCleanup(s1, "missingToken", false)
    else if (seen(s.history, tok)) enterCleanup(s1, "cycle", false)
    else if (s1.pagesUsed >= PAGES) enterCleanup(s1, "exhausted", false)
    else {
      ...s1,
      history: s.history.append(tok),
      phase: "authorized",
      retriesLeft: RETRIES,
      accepted: false,
      wrote: false,
      countOk: false
    }
  }

  // A replay cannot proceed over an orphaned stage.
  pure def unlinkFail(s: State): State = {
    val r = { ...s, stage: "orphaned", cleanupFailed: true, pendingRetry: false, phase: "failed" }
    if (s.pendingRetry) { ...r, outcome: "ioFailed" } else r
  }

  pure def is_enabled(s: State, o: str, tok: int, tr: bool): bool =
    if (o == "validateOk" or o == "validateBad") s.phase == "init"
    else if (o == "authorizeOk" or o == "authorizeDenied") s.phase == "validated"
    else if (o == "stageCreate") s.kind == "file" and s.phase == "authorized" and s.stage == "none"
    else if (o == "sign") s.phase == "authorized" and s.authorized and (s.kind != "file" or s.stage == "owned")
    else if (o == "send") s.phase == "signed" and s.authorized and s.freshSig
    else if (o == "trustFail" or o == "headAccept" or o == "headReject") s.phase == "sent"
    else if (o == "transientFail") s.phase == "sent" or s.phase == "accepted"
    else if (o == "writeBody") s.phase == "accepted" and s.accepted
    else if (o == "bodyOk" or o == "bodyBad") s.phase == "accepted"
    else if (o == "finish") s.phase == "complete" and s.kind == "bytes"
    else if (o == "pageAccept") s.phase == "complete" and s.kind == "list" and tok >= 0 and tok <= TOKENS
    else if (o == "closeOk" or o == "closeFail") s.phase == "complete" and s.kind == "file"
    else if (o == "renameOk" or o == "renameFail") s.phase == "closed"
    else if (o == "unlinkOk" or o == "unlinkFail") s.phase == "cleanup"
    else false

  pure def trans(s: State, o: str, tok: int, tr: bool): State =
    if (o == "validateOk") { ...s, phase: "validated" }
    else if (o == "validateBad") { ...s, phase: "failed", outcome: "rejected" }
    else if (o == "authorizeOk") { ...s, phase: "authorized", authorized: true }
    else if (o == "authorizeDenied") { ...s, phase: "failed", outcome: "denied" }
    else if (o == "stageCreate") { ...s, stage: "owned" }
    else if (o == "sign") { ...s, phase: "signed", freshSig: true }
    else if (o == "send") { ...s, phase: "sent", exchanges: s.exchanges + 1, freshSig: false }
    else if (o == "trustFail") enterCleanup(s, "trust", false)
    else if (o == "transientFail") failAttempt(s)
    else if (o == "headAccept") { ...s, phase: "accepted", accepted: true }
    else if (o == "headReject") enterCleanup(s, "rejected", false)
    else if (o == "writeBody") { ...s, wrote: true }
    else if (o == "bodyOk") { ...s, phase: "complete", countOk: true }
    else if (o == "bodyBad") enterCleanup(s, "ioFailed", false)
    else if (o == "finish") { ...s, phase: "done", outcome: "success" }
    else if (o == "pageAccept") pageAccept(s, tok, tr)
    else if (o == "closeOk") { ...s, phase: "closed", closed: true }
    else if (o == "closeFail") enterCleanup(s, "ioFailed", false)
    else if (o == "renameOk") { ...s, phase: "done", outcome: "success", published: true, stage: "none" }
    else if (o == "renameFail") enterCleanup(s, "ioFailed", false)
    else if (o == "unlinkOk") leaveCleanup({ ...s, stage: "none" })
    else if (o == "unlinkFail") unlinkFail(s)
    else s

  val OPS = Set(
    "validateOk", "validateBad", "authorizeOk", "authorizeDenied", "stageCreate", "sign", "send",
    "trustFail", "transientFail", "headAccept", "headReject", "writeBody", "bodyOk", "bodyBad",
    "finish", "pageAccept", "closeOk", "closeFail", "renameOk", "renameFail", "unlinkOk", "unlinkFail"
  )

  action start(k: str): bool = {
    all {
      st' = initState(k),
      lastOp' = "init",
      lastTok' = 0,
      lastTr' = false
    }
  }

  action init = {
    nondet k = Set("bytes", "file", "list").oneOf()
    start(k)
  }

  action advance(o: str, tok: int, tr: bool): bool = {
    all {
      is_enabled(st, o, tok, tr),
      st' = trans(st, o, tok, tr),
      lastOp' = o,
      lastTok' = tok,
      lastTr' = tr
    }
  }

  action step = {
    nondet o = OPS.oneOf()
    nondet tok = 0.to(TOKENS).oneOf()
    nondet tr = Set(false, true).oneOf()
    advance(o, tok, tr)
  }

  pure def terminal(s: State): bool = s.phase == "done" or s.phase == "failed"

  pure def unique(l: List[int]): bool =
    l.foldl(true, (acc, x) => acc and l.foldl(0, (n, y) => if (y == x) n + 1 else n) == 1)

  // Safety: authorized sends only, unchanged policy (never downgraded), bounded
  // attempts, no writes before head acceptance, no repeated cursor, no partial
  // list success, promotion only after a complete validated close, and no
  // owned stage on termination (unlink failure is reported, not hidden).
  val safe = all {
    st.signedMode,
    st.exchanges == 0 or st.authorized,
    st.exchanges <= PAGES * (RETRIES + 1),
    not(st.wrote) or st.accepted,
    length(st.history) <= PAGES,
    st.pagesUsed <= PAGES,
    st.retriesLeft >= 0,
    st.retriesLeft <= RETRIES,
    unique(st.history),
    not(st.outcome == "success" and st.kind == "list") or st.completeList,
    not(st.published) or (st.closed and st.countOk and st.kind == "file" and st.phase == "done" and st.outcome == "success"),
    not(terminal(st)) or st.stage != "owned",
    st.stage != "orphaned" or st.cleanupFailed,
    st.phase != "cleanup" or st.stage == "owned",
    st.phase != "done" or st.outcome == "success",
    st.phase != "failed" or st.outcome != "success"
  }

  // Reachability witnesses: each is expected to be violated.
  val neverPublished = not(st.published)
  val neverExhausted = st.outcome != "exhausted"
  val neverRejected = st.outcome != "rejected"
  val neverCycle = st.outcome != "cycle"
  val neverOrphaned = st.stage != "orphaned"
  val neverListSuccess = not(st.kind == "list" and st.outcome == "success")
  val neverBytesSuccess = not(st.kind == "bytes" and st.outcome == "success")
  val neverDenied = st.outcome != "denied"

  // Test exactly the same guarded transitions as the randomized runner.
  // Keeping complete histories allows the Odin driver to compare every field.
  action perform(o: str): bool = advance(o, 0, false)

  run publishedTest =
    start("file")
      .then(perform("validateOk")).then(perform("authorizeOk")).then(perform("stageCreate"))
      .then(perform("sign")).then(perform("send")).then(perform("transientFail"))
      .then(perform("unlinkOk")).then(perform("stageCreate")).then(perform("sign"))
      .then(perform("send")).then(perform("headAccept")).then(perform("bodyOk"))
      .then(perform("closeOk")).then(perform("renameOk"))
      .expect(safe and not(neverPublished))

  run exhaustedTest =
    start("bytes")
      .then(perform("validateOk")).then(perform("authorizeOk")).then(perform("sign"))
      .then(perform("send")).then(perform("transientFail")).then(perform("sign"))
      .then(perform("send")).then(perform("transientFail"))
      .expect(safe and not(neverExhausted))

  run rejectedTest =
    start("file")
      .then(perform("validateOk")).then(perform("authorizeOk")).then(perform("stageCreate"))
      .then(perform("sign")).then(perform("send")).then(perform("headReject"))
      .then(perform("unlinkOk"))
      .expect(safe and not(neverRejected))

  run cycleTest =
    start("list")
      .then(perform("validateOk")).then(perform("authorizeOk")).then(perform("sign"))
      .then(perform("send")).then(perform("headAccept")).then(perform("bodyOk"))
      .then(advance("pageAccept", 1, true)).then(perform("sign")).then(perform("send"))
      .then(perform("headAccept")).then(perform("bodyOk")).then(advance("pageAccept", 2, true))
      .then(perform("sign")).then(perform("send")).then(perform("headAccept"))
      .then(perform("bodyOk")).then(advance("pageAccept", 1, true))
      .expect(safe and not(neverCycle))

  run orphanedTest =
    start("file")
      .then(perform("validateOk")).then(perform("authorizeOk")).then(perform("stageCreate"))
      .then(perform("sign")).then(perform("send")).then(perform("transientFail"))
      .then(perform("unlinkFail"))
      .expect(safe and not(neverOrphaned))

  run listSuccessTest =
    start("list")
      .then(perform("validateOk")).then(perform("authorizeOk")).then(perform("sign"))
      .then(perform("send")).then(perform("headAccept")).then(perform("bodyOk"))
      .then(advance("pageAccept", 1, true)).then(perform("sign")).then(perform("send"))
      .then(perform("headAccept")).then(perform("bodyOk")).then(perform("pageAccept"))
      .expect(safe and not(neverListSuccess))

  run bytesSuccessTest =
    start("bytes")
      .then(perform("validateOk")).then(perform("authorizeOk")).then(perform("sign"))
      .then(perform("send")).then(perform("transientFail")).then(perform("sign"))
      .then(perform("send")).then(perform("headAccept")).then(perform("bodyOk"))
      .then(perform("finish"))
      .expect(safe and not(neverBytesSuccess))

  run deniedTest =
    start("bytes")
      .then(perform("validateOk")).then(perform("authorizeDenied"))
      .expect(safe and not(neverDenied))

}
