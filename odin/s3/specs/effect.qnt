// One write (PUT, DELETE, a copy, or a bucket made or removed) with retries against a server that
// may do the work and lose the answer, while another writer may change the object. `applied` is
// what the server really did for this call; the client never sees it. The client's rule is stated
// here on its own and is compared with the shipped code by odin/s3/replay_effect.
module effect {
  type Cfg = { kind: str, retries: int, old: bool }
  // kind: "put" | "create" | "replace" | "delete" | "copy" | "make" | "drop"
  // For "make" and "drop" the store is the bucket itself, and "theirs" is a bucket that somebody
  // else made or put an object into: it can be neither made again nor removed.
  // how: "dial" | "lost" | "cut" | "busy" | "deny" | "answer", and only for a copy, whose 200 may
  // come before the work: "late" | "inside" (a temporary or a final error document in the 200)
  // and "garbled" (a 200 whose document cannot be understood)
  type Last = { act: str, how: str, does: bool, rival: str }

  var cfg: Cfg
  var store: str        // "absent" | "old" | "ours" | "theirs"
  var applied: bool
  var attempts: int
  var phase: str        // "running" | "done"
  var err: str          // "" while running or after success
  var status: int       // of the last attempt, 0 when no answer arrived
  var effect: str       // "None" | "Unknown" | "Committed"
  var last: Last

  // ---- the server ---------------------------------------------------------------

  // "create" sends If-None-Match: *, "replace" sends If-Match with the tag of "old".
  pure def allowed(k: str, s: str): bool =
    if (k == "create" or k == "make") s == "absent"
    else if (k == "replace") s == "old"
    else if (k == "drop") s != "theirs"
    else true

  pure def removes(k: str): bool = k == "delete" or k == "drop"

  pure def refusal(k: str): int = if (k == "make" or k == "drop") 409 else 412

  pure def written(k: str): str = if (removes(k)) "absent" else "ours"

  pure def okStatus(k: str): int = if (removes(k)) 204 else 200

  // ---- the client's rule --------------------------------------------------------

  pure def judge(k: str, how: str, st: int): str =
    if (how == "dial") "Not_Sent"
    else if (how == "inside") "Refused"
    else if (k == "copy" and st == 200 and how != "answer") "Unclear"
    else if (st >= 200 and st <= 299) "Accepted"
    else if (how == "lost" or how == "busy") "Unclear"
    else "Refused"

  pure def add(e: str, r: str): str =
    if (e == "Committed" or r == "Accepted") "Committed"
    else if (r == "Unclear") "Unknown"
    else e

  pure def errorOf(k: str, how: str, st: int): str =
    if (how == "dial" or how == "lost" or how == "cut" or how == "busy" or how == "late") "Unavailable"
    else if (how == "inside") "Access_Denied"
    else if (how == "garbled") "Invalid_Response"
    else if (st == 403) "Access_Denied"
    else if (st == 412) "Precondition_Failed"
    else if (st == 409) "Http_Error"
    else if (st == 404) (if (k == "drop") "Not_Found_Bucket" else "Not_Found_Object")
    else ""

  action start(c: Cfg): bool = all {
    cfg' = c,
    store' = if (c.old) "old" else "absent",
    applied' = false, attempts' = 0, phase' = "running", err' = "", status' = 0,
    effect' = "None",
    last' = { act: "init", how: "", does: false, rival: "" },
  }

  action init = {
    nondet k = Set("put", "create", "replace", "delete", "copy", "make", "drop").oneOf()
    nondet r = Set(0, 1, 2).oneOf()
    nondet o = Set(true, false).oneOf()
    start({ kind: k, retries: r, old: o })
  }

  // One exchange. The rival writes first ("write", "remove" or ""). `does` says whether the
  // server did the work, where the answer does not say it: `open`. `rule` is the client's evidence rule.
  action exchangeWith(how: str, does: bool, rival: str, rule: (str, str, int) => str): bool = {
    val before = if (rival == "write") "theirs" else if (rival == "remove") "absent" else store
    val missing = removes(cfg.kind) and before == "absent"
    val can = allowed(cfg.kind, before)
    val copyOnly = how == "late" or how == "inside" or how == "garbled"
    val open = how == "lost" or how == "busy" or how == "late" or how == "garbled" or
      (how == "cut" and cfg.kind == "copy")
    val done = can and not(missing) and how != "inside" and
      (how == "answer" or (how == "cut" and not(open)) or (open and does))
    val st =
      if (how == "dial" or how == "lost") 0
      else if (how == "busy") 503
      else if (how == "deny") 403
      else if (missing) 404
      else if (not(can)) refusal(cfg.kind)
      else okStatus(cfg.kind)
    val again = how == "dial" or how == "lost" or how == "cut" or how == "busy" or how == "late"
    val ends = not(again) or attempts == cfg.retries
    all {
      phase == "running",
      // An answer whose body is cut exists only for an accepted PUT here.
      (how == "cut") implies (can and not(removes(cfg.kind))),
      copyOnly implies cfg.kind == "copy",
      not(open) implies not(does),
      does implies (can and not(missing)),
      (rival == "write") implies (store != "theirs"),
      (rival == "remove") implies (store != "absent"),
      cfg' = cfg,
      store' = if (done) written(cfg.kind) else before,
      applied' = (applied or done),
      attempts' = attempts + 1,
      phase' = if (ends) "done" else "running",
      err' = if (ends) errorOf(cfg.kind, how, st) else "",
      status' = st,
      effect' = add(effect, rule(cfg.kind, how, st)),
      last' = { act: "exchange", how: how, does: does, rival: rival },
    }
  }

  action exchange(how: str, does: bool, rival: str): bool = exchangeWith(how, does, rival, judge)

  action rest = all {
    phase == "done",
    cfg' = cfg, store' = store, applied' = applied, attempts' = attempts, phase' = phase,
    err' = err, status' = status, effect' = effect,
    last' = { act: "rest", how: "", does: false, rival: "" },
  }

  action step = {
    nondet how = Set("dial", "lost", "cut", "busy", "deny", "answer", "late", "inside", "garbled").oneOf()
    nondet does = Set(true, false).oneOf()
    nondet rival = Set("", "write", "remove").oneOf()
    any { exchange(how, does, rival), rest }
  }

  // ---- invariants ---------------------------------------------------------------

  // E1
  val none_is_true = (effect == "None") implies not(applied)
  val committed_is_true = (effect == "Committed") implies applied

  // E2: a decisive 412 or 409 was caused by somebody else's object or bucket, or by its absence,
  // and a decisive 404 by one that was already missing.
  val decisive = and {
    (err.in(Set("Precondition_Failed", "Http_Error")) and effect == "None") implies and {
      not(applied), store != "ours", not(allowed(cfg.kind, store)),
    },
    (err.in(Set("Not_Found_Object", "Not_Found_Bucket")) and effect == "None") implies and {
      not(applied), store == "absent",
    },
  }

  val success_is_true = (phase == "done" and err == "") implies (applied and effect == "Committed")

  val bounded = attempts <= cfg.retries + 1

  val safe = and { none_is_true, committed_is_true, decisive, success_is_true, bounded }

  // ---- runs ---------------------------------------------------------------------

  pure val CREATE: Cfg = { kind: "create", retries: 2, old: false }

  // Our own first write causes the later 412.
  run own_write_run = start(CREATE)
    .then(exchange("lost", true, "")).then(exchange("answer", false, ""))
    .expect(safe and err == "Precondition_Failed" and effect == "Unknown" and applied)

  run rival_run = start(CREATE)
    .then(exchange("dial", false, "")).then(exchange("answer", false, "write"))
    .expect(safe and err == "Precondition_Failed" and effect == "None")

  run cut_run = start(CREATE)
    .then(exchange("cut", false, "")).then(exchange("answer", false, ""))
    .expect(safe and err == "Precondition_Failed" and effect == "Committed")

  run delete_run = start({ kind: "delete", retries: 1, old: true })
    .then(exchange("lost", true, "")).then(exchange("answer", false, ""))
    .expect(safe and err == "Not_Found_Object" and effect == "Unknown")

  run exhausted_run = start({ kind: "replace", retries: 1, old: true })
    .then(exchange("busy", true, "")).then(exchange("dial", false, ""))
    .expect(safe and err == "Unavailable" and effect == "Unknown" and applied)

  run recovered_run = start({ kind: "put", retries: 2, old: true })
    .then(exchange("busy", false, "")).then(exchange("lost", true, "")).then(exchange("answer", false, ""))
    .expect(safe and err == "" and effect == "Committed")

  run denied_run = start({ kind: "delete", retries: 1, old: true })
    .then(exchange("deny", false, "")).then(rest)
    .expect(safe and err == "Access_Denied" and effect == "None" and store == "old")

  pure val COPY: Cfg = { kind: "copy", retries: 2, old: true }

  run copy_run = start(COPY)
    .then(exchange("late", false, "")).then(exchange("cut", true, "")).then(exchange("answer", false, ""))
    .expect(safe and err == "" and effect == "Committed")

  run copy_inside_run = start(COPY)
    .then(exchange("inside", false, "")).expect(safe and err == "Access_Denied" and effect == "None" and status == 200)

  run copy_late_run = start(COPY)
    .then(exchange("late", true, "")).then(exchange("inside", false, ""))
    .expect(safe and err == "Access_Denied" and effect == "Unknown" and applied)

  run copy_garbled_run = start(COPY)
    .then(exchange("garbled", true, "")).expect(safe and err == "Invalid_Response" and effect == "Unknown")

  // The 409 may be the answer to our own bucket.
  run make_run = start({ kind: "make", retries: 2, old: false })
    .then(exchange("lost", true, "")).then(exchange("answer", false, ""))
    .expect(safe and err == "Http_Error" and status == 409 and effect == "Unknown" and applied)

  run make_taken_run = start({ kind: "make", retries: 1, old: false })
    .then(exchange("dial", false, "")).then(exchange("answer", false, "write"))
    .expect(safe and err == "Http_Error" and effect == "None" and store == "theirs")

  run make_new_run = start({ kind: "make", retries: 1, old: false })
    .then(exchange("busy", false, "")).then(exchange("answer", false, ""))
    .expect(safe and err == "" and effect == "Committed" and store == "ours")

  pure val DROP: Cfg = { kind: "drop", retries: 1, old: true }

  run drop_run = start(DROP)
    .then(exchange("lost", true, "")).then(exchange("answer", false, ""))
    .expect(safe and err == "Not_Found_Bucket" and effect == "Unknown" and applied)

  run drop_filled_run = start(DROP)
    .then(exchange("lost", false, "")).then(exchange("answer", false, "write"))
    .expect(safe and err == "Http_Error" and effect == "Unknown" and not(applied) and store == "theirs")

  run drop_empty_run = start(DROP)
    .then(exchange("answer", false, "")).expect(safe and err == "" and status == 204 and store == "absent")

  // Wrong rules: the named invariant must fail.
  run wrong_lost_is_none_run = start(CREATE)
    .then(exchangeWith("lost", true, "", (k, h, s) => if (s == 0) "Not_Sent" else judge(k, h, s)))
    .then(exchange("answer", false, ""))
    .expect(not(none_is_true) and not(decisive))

  run wrong_busy_is_refused_run = start({ kind: "put", retries: 0, old: false })
    .then(exchangeWith("busy", true, "", (k, h, s) => if (h == "busy") "Refused" else judge(k, h, s)))
    .expect(not(none_is_true))

  run wrong_sent_is_committed_run = start(CREATE)
    .then(exchangeWith("lost", false, "", (k, h, s) => "Accepted"))
    .expect(not(committed_is_true))

  // A 200 alone is no proof for a copy.
  run wrong_status_is_enough_run = start(COPY)
    .then(exchangeWith("garbled", false, "", (k, h, s) => if (s == 200) "Accepted" else judge(k, h, s)))
    .expect(not(committed_is_true))

  run wrong_late_is_refused_run = start(COPY)
    .then(exchangeWith("late", true, "", (k, h, s) => if (h == "late") "Refused" else judge(k, h, s)))
    .expect(not(none_is_true))

  // "You own it already" is no proof that this call made it.
  run wrong_conflict_is_ours_run = start({ kind: "make", retries: 0, old: true })
    .then(exchangeWith("answer", false, "", (k, h, s) => if (s == 409) "Accepted" else judge(k, h, s)))
    .expect(not(committed_is_true))

  // Nor is a 404 a proof that nothing was removed, if an answer was lost before it.
  run wrong_missing_is_none_run = start(DROP)
    .then(exchangeWith("lost", true, "", (k, h, s) => if (k == "drop") "Refused" else judge(k, h, s)))
    .then(exchange("answer", false, ""))
    .expect(not(none_is_true) and not(decisive))
}
