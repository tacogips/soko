// One create-only upload (Upload_Options.create_only), from its committing request to the end:
// a PUT for a small source, the completing POST for one in parts. Another writer may put or
// remove the object at any time, and answers may be lost. `applied` and `replaced` are what the
// server really did for this call; the client never sees them. The client's rule is stated here
// on its own and is compared with the shipped code by odin/s3/replay_create.
module create {
  type Cfg = { parts: bool, retries: int, old: bool }
  type Last = { act: str, how: str, does: bool, rival: str }

  var cfg: Cfg
  var store: str        // "absent" | "theirs" | "ours"
  var applied: bool     // the server made our object at least once
  var replaced: bool    // it did so over the object of somebody else
  var open: bool        // the server still holds the parts
  var attempts: int     // of the committing request
  var phase: str        // "running" | "abort" | "done"
  var err: str
  var refusal: str      // "None" | "Exists" | "Conflict" | "Unsupported"
  var effect: str       // "None" | "Commit_Unknown" | "Committed"
  var cancelled: bool
  var abort: str        // "Unneeded" | "Succeeded" | "Failed" | "Unknown"
  var last: Last

  pure val AGAIN = "again"
  type Result = { err: str, refusal: str }

  // ---- the client's rule --------------------------------------------------------

  pure def resultOf(how: str, st: int): Result =
    if (how == "lost") { err: "Unavailable", refusal: "None" }
    else if (how == "busy") { err: AGAIN, refusal: "None" }
    else if (how == "embedded" or st == 412) { err: "Precondition_Failed", refusal: "Exists" }
    else if (st == 409) { err: "Http_Error", refusal: "Conflict" }
    else if (st == 501) { err: "Unsupported", refusal: "Unsupported" }
    else if (st == 404) { err: "Not_Found_Object", refusal: "None" }
    else if (st == 403) { err: "Access_Denied", refusal: "None" }
    else { err: "", refusal: "None" }

  pure def effectOf(before: str, how: str, r: Result): str =
    if (r.err == "") "Committed"
    else if (how == "lost" or how == "busy") "Commit_Unknown"
    else before

  action start(c: Cfg): bool = all {
    cfg' = c,
    store' = if (c.old) "theirs" else "absent",
    applied' = false, replaced' = false, open' = c.parts, attempts' = 0, phase' = "running",
    err' = "", refusal' = "None", effect' = "None", cancelled' = false, abort' = "Unneeded",
    last' = { act: "init", how: "", does: false, rival: "" },
  }

  action init = {
    nondet p = Set(true, false).oneOf()
    nondet r = Set(0, 1, 2).oneOf()
    nondet o = Set(true, false).oneOf()
    start({ parts: p, retries: r, old: o })
  }

  // One committing request. The rival acts first. `does` says for "lost" and "busy" whether the
  // server did the work. `cond` says whether the client sent If-None-Match: *.
  action commitWith(
    how: str, does: bool, rival: str, cond: bool,
    result: (str, int) => Result, effects: (str, str, Result) => str
  ): bool = {
    val before = if (rival == "write") "theirs" else if (rival == "remove") "absent" else store
    val taken = cond and before != "absent"
    val gone = cfg.parts and not(open)
    val can = not(taken) and not(gone)
    val works = can and (how == "answer" or ((how == "lost" or how == "busy") and does))
    val st =
      if (how == "lost") 0
      else if (how == "busy") 503
      else if (how == "deny") 403
      else if (how == "conflict") 409
      else if (how == "unknown") 501
      else if (how == "embedded") 200
      else if (taken) 412
      else if (gone) 404
      else 200
    val r = result(how, st)
    val again = r.err == AGAIN and attempts < cfg.retries
    val e = if (r.err == AGAIN) "Unavailable" else r.err
    all {
      phase == "running",
      // An error inside a 200 exists only for the completing request.
      (how == "embedded") implies (cfg.parts and taken),
      does implies ((how == "lost" or how == "busy") and can),
      (rival == "write") implies (store != "theirs"),
      (rival == "remove") implies (store != "absent"),
      cfg' = cfg,
      store' = if (works) "ours" else before,
      applied' = (applied or works),
      replaced' = (replaced or (works and before == "theirs")),
      open' = (open and not(works)),
      attempts' = attempts + 1,
      phase' = if (again) "running" else if (cfg.parts and e != "") "abort" else "done",
      err' = if (again) "" else e,
      refusal' = r.refusal,
      effect' = effects(effect, how, r),
      cancelled' = cancelled,
      abort' = abort,
      last' = { act: "commit", how: how, does: does, rival: rival },
    }
  }

  action commit(how: str, does: bool, rival: str): bool = commitWith(how, does, rival, true, resultOf, effectOf)

  // The caller cancels during the wait before a repeat.
  action cancel = all {
    phase == "running", last.act == "commit",
    cfg' = cfg, store' = store, applied' = applied, replaced' = replaced, open' = open,
    attempts' = attempts, phase' = if (cfg.parts) "abort" else "done", err' = "Invalid_Input",
    refusal' = refusal, effect' = effect, cancelled' = true, abort' = abort,
    last' = { act: "cancel", how: "", does: false, rival: "" },
  }

  // The one request that removes the parts. `does` matters for "lost" only.
  action clean(how: str, does: bool): bool = all {
    phase == "abort",
    how == "answer" or how == "lost",
    does implies (how == "lost" and open),
    cfg' = cfg, store' = store, applied' = applied, replaced' = replaced,
    open' = if (how == "lost") (open and not(does)) else false,
    attempts' = attempts, phase' = "done", err' = err, refusal' = refusal, effect' = effect,
    cancelled' = cancelled,
    abort' = if (how == "lost") "Unknown" else if (open) "Succeeded" else "Failed",
    last' = { act: "clean", how: how, does: does, rival: "" },
  }

  action rest = all {
    phase == "done",
    cfg' = cfg, store' = store, applied' = applied, replaced' = replaced, open' = open,
    attempts' = attempts, phase' = phase, err' = err, refusal' = refusal, effect' = effect,
    cancelled' = cancelled, abort' = abort,
    last' = { act: "rest", how: "", does: false, rival: "" },
  }

  action step = {
    nondet how = Set("answer", "embedded", "lost", "busy", "deny", "conflict", "unknown").oneOf()
    nondet does = Set(true, false).oneOf()
    nondet rival = Set("", "write", "remove").oneOf()
    any { commit(how, does, rival), cancel, clean(how, does), rest }
  }

  // ---- invariants ---------------------------------------------------------------

  // U1
  val never_replaces = not(replaced)

  // U2: an ended call with effect None made nothing; "exists" is then somebody else's object.
  val none_is_true = (effect == "None") implies not(applied)
  val exists_is_true = (refusal == "Exists" and effect == "None") implies store == "theirs"
  val refused_is_failure = (phase != "running" and refusal != "None") implies err != ""
  val success_is_true = (phase == "done" and err == "") implies and {
    applied, effect == "Committed", refusal == "None", abort == "Unneeded",
  }

  // U3
  val parts_are_cleaned = (phase == "done" and cfg.parts and err != "") implies abort != "Unneeded"
  val left_is_told = (phase == "done" and open) implies abort == "Unknown"

  val bounded = attempts <= cfg.retries + 1

  val safe = and {
    never_replaces, none_is_true, exists_is_true, refused_is_failure, success_is_true,
    parts_are_cleaned, left_is_told, bounded,
  }

  // ---- runs ---------------------------------------------------------------------

  pure val PARTS: Cfg = { parts: true, retries: 2, old: false }
  pure val SMALL: Cfg = { parts: false, retries: 2, old: false }

  run made_run = start(PARTS).then(commit("answer", false, "")).then(rest)
    .expect(safe and err == "" and store == "ours")

  run small_run = start(SMALL).then(commit("busy", false, "")).then(commit("answer", false, ""))
    .expect(safe and err == "" and store == "ours" and attempts == 2)

  run exists_run = start({ ...PARTS, old: true }).then(commit("answer", false, "")).then(clean("answer", false))
    .expect(safe and refusal == "Exists" and effect == "None" and abort == "Succeeded" and store == "theirs")

  run small_exists_run = start(SMALL).then(commit("answer", false, "write"))
    .expect(safe and refusal == "Exists" and effect == "None" and phase == "done")

  // The rival is faster than the completing request; the error comes inside a 200.
  run rival_run = start(PARTS).then(commit("embedded", false, "write")).then(clean("lost", false))
    .expect(safe and refusal == "Exists" and effect == "None" and abort == "Unknown" and open)

  // Our own first request made the object that refuses the second.
  run own_run = start(PARTS).then(commit("busy", true, "")).then(commit("answer", false, "")).then(clean("answer", false))
    .expect(safe and refusal == "Exists" and effect == "Commit_Unknown" and applied and abort == "Failed")

  run small_own_run = start(SMALL).then(commit("busy", true, "")).then(commit("answer", false, ""))
    .expect(safe and refusal == "Exists" and effect == "Commit_Unknown" and applied)

  run lost_run = start(PARTS).then(commit("lost", true, "")).then(clean("lost", false))
    .expect(safe and err == "Unavailable" and refusal == "None" and effect == "Commit_Unknown")

  // The parts are gone, because the first request used them, and then the object is removed.
  run gone_run = start(PARTS).then(commit("busy", true, "")).then(commit("answer", false, "remove")).then(clean("answer", false))
    .expect(safe and err == "Not_Found_Object" and effect == "Commit_Unknown")

  run conflict_run = start(PARTS).then(commit("conflict", false, "")).then(clean("answer", false))
    .expect(safe and refusal == "Conflict" and effect == "None")

  run unknown_run = start(PARTS).then(commit("unknown", false, "")).then(clean("answer", false))
    .expect(safe and refusal == "Unsupported" and effect == "None" and store == "absent")

  run spent_run = start({ ...SMALL, retries: 1 }).then(commit("busy", true, "")).then(commit("busy", false, ""))
    .expect(safe and err == "Unavailable" and effect == "Commit_Unknown")

  run cancel_run = start(PARTS).then(commit("busy", true, "")).then(cancel).then(clean("answer", false))
    .expect(safe and cancelled and effect == "Commit_Unknown" and abort == "Failed")

  run denied_run = start(PARTS).then(commit("deny", false, "")).then(clean("answer", false))
    .expect(safe and err == "Access_Denied" and refusal == "None" and effect == "None")

  // Wrong rules: the named invariant must fail.
  run wrong_fallback_run = start({ ...PARTS, old: true })
    .then(commitWith("answer", false, "", false, resultOf, effectOf))
    .expect(not(never_replaces))

  run wrong_plain_refusal_run = start(SMALL).then(commit("busy", true, ""))
    .then(commitWith("answer", false, "", true, resultOf, (e, h, r) => "None"))
    .expect(not(none_is_true) and not(exists_is_true))

  run wrong_exists_is_success_run = start({ ...SMALL, old: true })
    .then(commitWith("answer", false, "", true, (h, s) => { err: "", refusal: "Exists" }, effectOf))
    .expect(not(refused_is_failure) and not(success_is_true))

  // The parts stay and nobody is told.
  run wrong_quiet_end_run = start(PARTS).then(commit("deny", false, "")).then(all {
      cfg' = cfg, store' = store, applied' = applied, replaced' = replaced, open' = open,
      attempts' = attempts, phase' = "done", err' = err, refusal' = refusal, effect' = effect,
      cancelled' = cancelled, abort' = abort, last' = last,
    })
    .expect(not(parts_are_cleaned) and not(left_is_told))

  run wrong_endless_run = start({ ...SMALL, retries: 0 }).then(commit("busy", false, "")).then(all {
      cfg' = cfg, store' = store, applied' = applied, replaced' = replaced, open' = open,
      attempts' = 2, phase' = "done", err' = err, refusal' = refusal, effect' = effect,
      cancelled' = cancelled, abort' = abort, last' = last,
    })
    .expect(not(bounded))
}
