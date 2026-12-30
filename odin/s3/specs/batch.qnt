// One DeleteObjects request for two keys with retries, against a server that may do any part of
// the work and lose the answer, answer 200 with an error inside, or leave a key out of its list.
// `did` is what the server really carried out for this call; the client never sees it. The
// client's rules are stated here on their own and are compared with the shipped code by
// odin/s3/replay_batch.
module batch {
  type Two = { a: bool, b: bool }
  type Words = { a: str, b: str }
  type Cfg = { retries: int, old: Two }
  // how: "dial" | "lost" | "cut" | "busy" | "deny" | "late" | "inside" | "garbled" | "answer"
  // say, for "answer": "deleted" | "denied" | "failed" (a temporary error) | "silent" | "both"
  type Last = { act: str, how: str, does: Two, say: Words, stranger: bool }

  var cfg: Cfg
  var store: Two        // which objects are there
  var did: Two
  var attempts: int
  var phase: str        // "running" | "done"
  var err: str          // "" while running or after success
  var status: int       // of the last attempt, 0 when no answer arrived
  var effect: str       // of the whole call
  var outcome: Words    // "" without a report, "Deleted" | "Failed" | "Unclear"
  var effects: Words    // for each key, "" without a report
  var last: Last

  // ---- the client's rules -------------------------------------------------------

  pure def judge(how: str): str =
    if (how == "dial") "Not_Sent"
    else if (how == "deny" or how == "inside") "Refused"
    else "Unclear"

  pure def add(e: str, r: str): str =
    if (e == "Committed" or r == "Accepted") "Committed"
    else if (r == "Unclear") "Unknown"
    else e

  pure def outcomeOf(say: str): str =
    if (say == "deleted") "Deleted"
    else if (say == "denied" or say == "failed") "Failed"
    else "Unclear"

  pure def replyOf(say: str): str =
    if (say == "deleted") "Accepted" else if (say == "denied") "Refused" else "Unclear"

  pure def errorOf(how: str): str =
    if (how == "deny" or how == "inside") "Access_Denied"
    else if (how == "garbled") "Invalid_Response"
    else "Unavailable"

  pure def failedAs(say: str): str = if (say == "denied") "Access_Denied" else "Unavailable"

  pure def reportError(say: Words, stranger: bool): str =
    if (outcomeOf(say.a) == "Failed") failedAs(say.a)
    else if (outcomeOf(say.b) == "Failed") failedAs(say.b)
    else if (say.a != "deleted" or say.b != "deleted" or stranger) "Invalid_Response"
    else ""

  // ---- steps --------------------------------------------------------------------

  pure val NO: Two = { a: false, b: false }
  pure val NOTHING: Words = { a: "", b: "" }

  action start(c: Cfg): bool = all {
    cfg' = c,
    store' = c.old,
    did' = NO,
    attempts' = 0,
    phase' = "running",
    err' = "",
    status' = 0,
    effect' = "None",
    outcome' = NOTHING,
    effects' = NOTHING,
    last' = { act: "init", how: "", does: NO, say: NOTHING, stranger: false },
  }

  action init = {
    nondet r = Set(0, 1, 2).oneOf()
    nondet a = Set(true, false).oneOf()
    nondet b = Set(true, false).oneOf()
    start({ retries: r, old: { a: a, b: b } })
  }

  // `does` says which keys the server deleted, where the answer does not say it.
  // `keyEffect` is the client's rule for one key: the effect of the earlier attempts, and the entry.
  action exchangeWith(how: str, does: Two, say: Words, stranger: bool, keyOutcome: str => str,
      keyEffect: (str, str) => str): bool = {
    val listed = how == "answer"
    val open = Set("lost", "cut", "busy", "late", "garbled").contains(how)
    val again = Set("dial", "lost", "cut", "busy", "late").contains(how)
    val ends = not(again) or attempts == cfg.retries
    pure def allows(w: str, d: bool): bool =
      if (listed) w != "" and ((w == "deleted" or w == "denied") implies not(d))
      else w == "" and (d implies open)
    pure def works(w: str, d: bool): bool = w == "deleted" or d
    val now = { a: works(say.a, does.a), b: works(say.b, does.b) }
    val ea = keyEffect(effect, say.a)
    val eb = keyEffect(effect, say.b)
    all {
      phase == "running",
      allows(say.a, does.a),
      allows(say.b, does.b),
      stranger implies listed,
      cfg' = cfg,
      store' = { a: store.a and not(now.a), b: store.b and not(now.b) },
      did' = { a: did.a or now.a, b: did.b or now.b },
      attempts' = attempts + 1,
      phase' = if (ends) "done" else "running",
      err' = if (listed) reportError(say, stranger) else if (ends) errorOf(how) else "",
      status' = if (how == "dial" or how == "lost") 0 else if (how == "busy") 503
        else if (how == "deny") 403 else 200,
      effect' = if (listed) (if (ea == "Committed" or eb == "Committed") "Committed"
          else if (ea == "Unknown" or eb == "Unknown") "Unknown" else "None")
        else add(effect, judge(how)),
      outcome' = if (listed) { a: keyOutcome(say.a), b: keyOutcome(say.b) } else NOTHING,
      effects' = if (listed) { a: ea, b: eb } else NOTHING,
      last' = { act: "exchange", how: how, does: does, say: say, stranger: stranger },
    }
  }

  pure def effectAfter(e: str, w: str): str = add(e, replyOf(w))

  action exchange(how: str, does: Two, say: Words, stranger: bool): bool =
    exchangeWith(how, does, say, stranger, outcomeOf, effectAfter)

  action rest = all {
    phase == "done",
    cfg' = cfg, store' = store, did' = did, attempts' = attempts, phase' = phase, err' = err,
    status' = status, effect' = effect, outcome' = outcome, effects' = effects,
    last' = { act: "rest", how: "", does: NO, say: NOTHING, stranger: false },
  }

  action withoutReport = {
    nondet how = Set("dial", "lost", "cut", "busy", "deny", "late", "inside", "garbled").oneOf()
    nondet da = Set(true, false).oneOf()
    nondet db = Set(true, false).oneOf()
    exchange(how, { a: da, b: db }, NOTHING, false)
  }

  action withReport = {
    nondet da = Set(true, false).oneOf()
    nondet db = Set(true, false).oneOf()
    nondet wa = Set("deleted", "denied", "failed", "silent", "both").oneOf()
    nondet wb = Set("deleted", "denied", "failed", "silent", "both").oneOf()
    nondet s = Set(true, false).oneOf()
    exchange("answer", { a: da, b: db }, { a: wa, b: wb }, s)
  }

  // Two choices, so that a checker does not try every report with every other fate.
  action step = any { withoutReport, withReport, rest }

  // ---- invariants ---------------------------------------------------------------

  // D2: a key is called deleted, and the call a success, only if the server did it.
  val deleted_is_true = and {
    outcome.a == "Deleted" implies did.a,
    outcome.b == "Deleted" implies did.b,
  }
  val success_is_true = (phase == "done" and err == "") implies and {
    did.a, did.b, not(store.a), not(store.b), outcome == { a: "Deleted", b: "Deleted" },
  }

  // "None" for a key, or for the call, is said only if nothing was done.
  val none_is_true = and {
    effects.a == "None" implies not(did.a),
    effects.b == "None" implies not(did.b),
    effect == "None" implies did == NO,
  }
  val committed_is_true = (effect == "Committed") implies (did.a or did.b)

  // D1: a report names both keys or none.
  val both_or_none = (outcome.a == "") == (outcome.b == "")

  val bounded = attempts <= cfg.retries + 1

  val safe = and { deleted_is_true, success_is_true, none_is_true, committed_is_true, both_or_none, bounded }

  // ---- runs ---------------------------------------------------------------------

  pure val BOTH: Cfg = { retries: 1, old: { a: true, b: true } }
  pure val GONE: Words = { a: "deleted", b: "deleted" }

  run all_run = start({ retries: 1, old: { a: true, b: false } })
    .then(exchange("answer", NO, GONE, false)).then(rest)
    .expect(safe and err == "" and effect == "Committed")

  run some_run = start(BOTH)
    .then(exchange("answer", NO, { a: "deleted", b: "denied" }, false))
    .expect(safe and err == "Access_Denied" and effects == { a: "Committed", b: "None" } and store.b)

  run temporary_run = start(BOTH)
    .then(exchange("answer", { a: true, b: false }, { a: "failed", b: "deleted" }, false))
    .expect(safe and err == "Unavailable" and effects.a == "Unknown" and attempts == 1)

  run silent_run = start(BOTH)
    .then(exchange("answer", { a: false, b: true }, { a: "deleted", b: "silent" }, false))
    .expect(safe and err == "Invalid_Response" and outcome.b == "Unclear" and effects.b == "Unknown")

  run both_run = start(BOTH)
    .then(exchange("answer", NO, { a: "both", b: "deleted" }, false))
    .expect(safe and err == "Invalid_Response" and outcome.a == "Unclear")

  run stranger_run = start(BOTH)
    .then(exchange("answer", NO, GONE, true)).expect(safe and err == "Invalid_Response" and outcome == { a: "Deleted", b: "Deleted" })

  // The first attempt deleted a and lost the answer; then the right was taken away.
  run lost_run = start(BOTH)
    .then(exchange("lost", { a: true, b: false }, NOTHING, false))
    .then(exchange("answer", NO, { a: "denied", b: "denied" }, false))
    .expect(safe and err == "Access_Denied" and effects == { a: "Unknown", b: "Unknown" })

  run late_run = start({ retries: 2, old: { a: true, b: true } })
    .then(exchange("late", { a: true, b: false }, NOTHING, false)).then(exchange("cut", NO, NOTHING, false))
    .then(exchange("answer", NO, GONE, false)).expect(safe and err == "")

  run inside_run = start(BOTH)
    .then(exchange("inside", NO, NOTHING, false)).expect(safe and err == "Access_Denied" and effect == "None" and status == 200)

  run garbled_run = start(BOTH)
    .then(exchange("garbled", { a: true, b: true }, NOTHING, false)).expect(safe and err == "Invalid_Response" and effect == "Unknown")

  run denied_run = start(BOTH)
    .then(exchange("deny", NO, NOTHING, false)).expect(safe and err == "Access_Denied" and effect == "None")

  run spent_run = start(BOTH)
    .then(exchange("dial", NO, NOTHING, false)).then(exchange("busy", { a: false, b: true }, NOTHING, false))
    .expect(safe and err == "Unavailable" and effect == "Unknown")

  // Wrong rules: the named invariant must fail.
  run wrong_silent_is_deleted_run = start(BOTH)
    .then(exchangeWith("answer", NO, { a: "deleted", b: "silent" }, false,
      w => if (w == "silent") "Deleted" else outcomeOf(w), (e, w) => add(e, replyOf(w))))
    .expect(not(deleted_is_true))

  run wrong_failed_is_refused_run = start(BOTH)
    .then(exchangeWith("answer", { a: true, b: false }, { a: "failed", b: "denied" }, false,
      outcomeOf, (e, w) => add(e, if (w == "failed") "Refused" else replyOf(w))))
    .expect(not(none_is_true))

  run wrong_forgets_earlier_run = start(BOTH)
    .then(exchange("lost", { a: true, b: false }, NOTHING, false))
    .then(exchangeWith("answer", NO, { a: "denied", b: "denied" }, false,
      outcomeOf, (e, w) => add("None", replyOf(w))))
    .expect(not(none_is_true))

  run wrong_answer_is_commit_run = start(BOTH)
    .then(exchangeWith("answer", NO, { a: "denied", b: "denied" }, false, outcomeOf, (e, w) => "Committed"))
    .expect(not(committed_is_true))
}
