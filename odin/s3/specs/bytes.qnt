// One call of upload_bytes in parts: workers send parts of the caller's memory at the same time,
// repeat a part after a temporary failure, and stop at the first final failure or when the caller
// cancels. A free worker gets the next part at once, so a claim belongs to the step that made the
// worker free. How the committing request is repeated and refused is the subject of create.qnt.
module bytes {
  type Cfg = { parts: int, workers: int, only: bool, old: bool }
  // act: "init" | "answer" | "late" | "cancel" | "commit" | "clean" | "rest"
  type Last = { act: str, part: int, kind: str }

  var cfg: Cfg
  var given: int             // first part that was not claimed
  var held: Set[int]         // parts whose request waits for an answer
  var acked: Set[int]        // parts that the client counts as stored
  var tries: int -> int      // requests sent for each part
  var stored: int -> int     // part of the upload -> piece of the memory the server got for it
  var told: Set[int]         // parts that the progress hook has heard of
  var stopped: bool
  var claimed: int           // `given` when the upload was stopped
  var object: str            // "absent" | "theirs" | "ours"
  var made: int -> int       // the pieces of our object, NOTHING before it is made
  var open: bool             // the server still holds the parts
  var phase: str             // "running" | "abort" | "done"
  var err: str
  var part: int              // the part that failed first, from 1; 0: none
  var cancelled: bool
  var refused: bool          // the object of somebody else was there
  var effect: str            // "None" | "Commit_Unknown" | "Committed"
  var abort: str             // "Unneeded" | "Succeeded" | "Failed"
  var last: Last

  pure val NOTHING = 0 - 1
  pure val RETRIES = 1
  pure val PARTS = 0.to(2)
  pure val CFGS = Set(
    { parts: 3, workers: 2, only: false, old: true },
    { parts: 3, workers: 3, only: true, old: false },
    { parts: 3, workers: 2, only: true, old: true },
    { parts: 3, workers: 1, only: false, old: false },
    { parts: 2, workers: 2, only: true, old: false })
  // ok: 200 with a tag. busy: 503. lost: the part arrived, its answer did not. denied: 403.
  // untagged: 200 without a tag.
  pure val KINDS = Set("ok", "busy", "lost", "denied", "untagged")

  pure def min(a: int, b: int): int = if (a < b) a else b
  pure def finalError(kind: str): str =
    if (kind == "busy" or kind == "lost") "Unavailable"
    else if (kind == "denied") "Access_Denied" else "Invalid_Response"
  pure def arrives(kind: str): bool = kind == "ok" or kind == "lost" or kind == "untagged"

  // ---- the client's rules, parameters so that wrong ones can be tried --------------

  type Rules = {
    again: bool,   // a free worker claims although the upload was stopped
    same: bool,    // a claim does not move `given`
    shifted: bool, // a worker sends the piece that was next when it was free, not that of its part
    early: bool,   // completes with a part missing
    deaf: bool,    // an acknowledged part is not reported
    quiet: bool,   // ends without removing the parts
    loose: bool,   // completes without the condition of a create-only upload
  }
  pure val RIGHT: Rules = { again: false, same: false, shifted: false, early: false, deaf: false, quiet: false, loose: false }

  // ---- actions ----------------------------------------------------------------------

  action start(c: Cfg): bool = {
    val n = min(c.workers, c.parts)
    all {
      cfg' = c, given' = n, held' = 0.to(n - 1), acked' = Set(),
      tries' = PARTS.mapBy(p => if (p < n) 1 else 0),
      stored' = PARTS.mapBy(p => NOTHING), told' = Set(), stopped' = false, claimed' = 0,
      object' = if (c.old) "theirs" else "absent", made' = PARTS.mapBy(p => NOTHING), open' = true,
      phase' = "running", err' = "", part' = 0, cancelled' = false, refused' = false,
      effect' = "None", abort' = "Unneeded",
      last' = { act: "init", part: 0, kind: "" },
    }
  }

  action init = {
    nondet c = CFGS.oneOf()
    start(c)
  }

  // What no part and no cancel changes.
  action same_end: bool = all { object' = object, made' = made, open' = open, refused' = refused, effect' = effect, abort' = abort }

  action answerWith(p: int, kind: str, r: Rules): bool = {
    val repeat = (kind == "busy" or kind == "lost") and tries.get(p) <= RETRIES
    val gives_up = kind != "ok" and not(repeat)
    val claims = (kind == "ok" or (gives_up and r.again)) and given < cfg.parts
    all {
      phase == "running", not(stopped), held.contains(p),
      cfg' = cfg,
      given' = if (claims and not(r.same)) given + 1 else given,
      held' = (if (repeat) held else held.exclude(Set(p))).union(if (claims) Set(given) else Set()),
      acked' = if (kind == "ok") acked.union(Set(p)) else acked,
      tries' = PARTS.mapBy(i => tries.get(i) + (if ((repeat and i == p) or (claims and i == given)) 1 else 0)),
      stored' = if (arrives(kind)) stored.put(p, if (r.shifted) given - 1 else p) else stored,
      told' = if (kind == "ok" and not(r.deaf)) told.union(Set(p)) else told,
      stopped' = gives_up,
      claimed' = if (gives_up) given else claimed,
      phase' = if (gives_up and held == Set(p) and not(claims)) "abort" else phase,
      err' = if (gives_up) finalError(kind) else err,
      part' = if (gives_up) p + 1 else part,
      cancelled' = cancelled, same_end,
      last' = { act: "answer", part: p, kind: kind },
    }
  }
  action answer(p: int, kind: str): bool = answerWith(p, kind, RIGHT)

  // An answer after the stop. The part counts if it was stored, nothing is repeated, and the caller
  // hears no more. After a cancel only "ok": what else the client says then depends on which
  // thread is first, and the first cause stays either way.
  action late(p: int, kind: str): bool = all {
    phase == "running", stopped, held.contains(p),
    kind == "ok" or (kind == "busy" and not(cancelled)),
    cfg' = cfg, given' = given, held' = held.exclude(Set(p)),
    acked' = if (kind == "ok") acked.union(Set(p)) else acked,
    tries' = tries, stored' = if (kind == "ok") stored.put(p, p) else stored, told' = told,
    stopped' = stopped, claimed' = claimed,
    phase' = if (held == Set(p)) "abort" else phase,
    err' = err, part' = part, cancelled' = cancelled, same_end,
    last' = { act: "late", part: p, kind: kind },
  }

  // One worker sends on the calling thread, which cannot ask the caller while a request waits.
  action cancel: bool = all {
    phase == "running", not(stopped), cfg.workers > 1,
    cfg' = cfg, given' = given, held' = held, acked' = acked, tries' = tries, stored' = stored, told' = told,
    stopped' = true, claimed' = given, phase' = if (held == Set()) "abort" else phase,
    err' = "Invalid_Input", part' = 0, cancelled' = true, same_end,
    last' = { act: "cancel", part: 0, kind: "" },
  }

  // The completing request. kind: "answer", or "lost": the server worked and nobody hears of it.
  action commitWith(kind: str, r: Rules): bool = {
    val taken = cfg.only and object != "absent" and not(r.loose)
    val works = not(taken)
    all {
      phase == "running", not(stopped), held == Set(),
      acked == 0.to(cfg.parts - 1) or r.early,
      (kind == "lost") implies works,
      cfg' = cfg, given' = given, held' = held, acked' = acked, tries' = tries, stored' = stored, told' = told,
      stopped' = stopped, claimed' = claimed,
      object' = if (works) "ours" else object, made' = if (works) stored else made, open' = not(works),
      phase' = if (works and kind == "answer") "done" else "abort",
      err' = if (kind == "lost") "Unavailable" else if (taken) "Precondition_Failed" else "",
      part' = 0, cancelled' = cancelled, refused' = taken,
      effect' = if (kind == "lost") "Commit_Unknown" else if (taken) "None" else "Committed",
      abort' = abort,
      last' = { act: "commit", part: 0, kind: kind },
    }
  }
  action commit(kind: str): bool = commitWith(kind, RIGHT)

  // The one request that removes the parts, after every worker has ended.
  action cleanWith(r: Rules): bool = all {
    phase == "abort",
    cfg' = cfg, given' = given, held' = held, acked' = acked, tries' = tries, stored' = stored, told' = told,
    stopped' = stopped, claimed' = claimed, object' = object, made' = made,
    open' = (open and r.quiet), phase' = "done", err' = err, part' = part, cancelled' = cancelled,
    refused' = refused, effect' = effect,
    abort' = if (r.quiet) abort else if (open) "Succeeded" else "Failed",
    last' = { act: "clean", part: 0, kind: "" },
  }
  action clean: bool = cleanWith(RIGHT)

  action rest: bool = all {
    phase == "done",
    cfg' = cfg, given' = given, held' = held, acked' = acked, tries' = tries, stored' = stored, told' = told,
    stopped' = stopped, claimed' = claimed, phase' = phase, err' = err, part' = part, cancelled' = cancelled,
    same_end,
    last' = { act: "rest", part: 0, kind: "" },
  }

  action answers = {
    nondet p = PARTS.oneOf()
    nondet kind = KINDS.oneOf()
    answer(p, kind)
  }
  // Twice as many good answers, so that more random traces get to the end.
  action good = {
    nondet p = PARTS.oneOf()
    answer(p, "ok")
  }
  action lates = {
    nondet p = PARTS.oneOf()
    nondet kind = Set("ok", "busy").oneOf()
    late(p, kind)
  }
  action commits = {
    nondet kind = Set("answer", "lost").oneOf()
    commit(kind)
  }

  action step = any { answers, good, lates, cancel, commits, clean, rest }

  // ---- invariants -------------------------------------------------------------------

  // B1: our object is the caller's memory, every piece at its place.
  val exact = and {
    (object == "ours") implies PARTS.forall(p => made.get(p) == (if (p < cfg.parts) p else NOTHING)),
    (phase == "done" and err == "") implies object == "ours",
  }

  // B2: a part has one worker, and a stored part is not sent again.
  val one_owner = and {
    held.intersect(acked) == Set(),
    held.size() <= cfg.workers,
    held.union(acked).forall(p => p < given),
    not(stopped) implies held.size() + acked.size() == given,
    PARTS.forall(p => tries.get(p) <= RETRIES + 1),
  }

  // B3: nothing starts after the stop, and no request waits when the parts are removed or the
  // call ends: the memory belongs to the caller again.
  val quiet = and {
    stopped implies given == claimed,
    phase != "running" implies held == Set(),
  }

  // B4: only a call without a failure makes the object, and never over that of somebody else
  // when it was asked not to.
  val earned = and {
    stopped implies object != "ours",
    (cfg.only and cfg.old) implies object == "theirs",
    refused implies (object == "theirs" and err != ""),
  }

  // B5: the caller learns what happened, and the parts do not stay.
  val honest = and {
    (phase == "done") implies ((err == "") iff (effect == "Committed")),
    (effect == "None") implies object != "ours",
    (phase == "done") implies not(open),
    (phase == "done" and err != "") implies abort != "Unneeded",
  }

  // B6: what is reported is stored, and before the completion everything is reported.
  val heard = and {
    told.subseteq(acked),
    not(stopped) implies told == acked,
  }

  val safe = and { exact, one_owner, quiet, earned, honest, heard }

  // ---- runs -------------------------------------------------------------------------

  pure val PLAIN: Cfg = { parts: 3, workers: 2, only: false, old: true }
  pure val WIDE: Cfg = { parts: 3, workers: 3, only: true, old: false }
  pure val TAKEN: Cfg = { parts: 3, workers: 2, only: true, old: true }
  pure val ALONE: Cfg = { parts: 3, workers: 1, only: false, old: false }
  pure val SHORT: Cfg = { parts: 2, workers: 2, only: true, old: false }

  run whole_run = start(PLAIN).then(answer(1, "ok")).then(answer(2, "ok")).then(answer(0, "ok"))
    .then(commit("answer")).then(rest).expect(safe and err == "" and made.get(2) == 2)
  run backwards_run = start(WIDE).then(answer(2, "ok")).then(answer(1, "ok")).then(answer(0, "ok"))
    .then(commit("answer")).expect(safe and err == "" and object == "ours")
  run alone_run = start(ALONE).then(answer(0, "ok")).then(answer(1, "busy")).then(answer(1, "ok"))
    .then(answer(2, "ok")).then(commit("answer")).expect(safe and err == "" and tries.get(1) == 2)
  run repeated_run = start(SHORT).then(answer(0, "lost")).then(answer(1, "busy")).then(answer(1, "ok"))
    .then(answer(0, "ok")).then(commit("answer")).expect(safe and err == "")
  run taken_run = start(TAKEN).then(answer(0, "ok")).then(answer(1, "ok")).then(answer(2, "ok"))
    .then(commit("answer")).then(clean).expect(safe and refused and effect == "None" and abort == "Succeeded")
  run lost_run = start(WIDE).then(answer(0, "ok")).then(answer(2, "ok")).then(answer(1, "ok"))
    .then(commit("lost")).then(clean).expect(safe and effect == "Commit_Unknown" and abort == "Failed")
  run denied_run = start(WIDE).then(answer(1, "denied")).then(late(2, "ok")).then(late(0, "busy")).then(clean)
    .expect(safe and err == "Access_Denied" and part == 2 and tries.get(0) == 1 and told == Set())
  run untagged_run = start(PLAIN).then(answer(0, "ok")).then(answer(2, "untagged")).then(late(1, "ok")).then(clean)
    .expect(safe and err == "Invalid_Response" and part == 3 and told == Set(0))
  // The third part is never sent.
  run unsent_run = start(TAKEN).then(answer(0, "busy")).then(answer(0, "lost")).then(late(1, "ok")).then(clean)
    .expect(safe and err == "Unavailable" and part == 1 and given == 2)
  run alone_fails_run = start(ALONE).then(answer(0, "ok")).then(answer(1, "denied")).then(clean)
    .expect(safe and part == 2 and given == 2)
  run cancel_run = start(PLAIN).then(answer(0, "ok")).then(cancel).then(late(2, "ok")).then(late(1, "ok")).then(clean)
    .expect(safe and cancelled and part == 0 and told == Set(0))
  run cancel_last_run = start(SHORT).then(answer(1, "ok")).then(answer(0, "ok")).then(cancel).then(clean)
    .expect(safe and cancelled and object == "absent")

  // Wrong rules: the named invariant must fail.
  run wrong_again_run = start(PLAIN).then(answerWith(0, "denied", { ...RIGHT, again: true })).expect(not(quiet))
  run wrong_same_run = start(PLAIN).then(answerWith(0, "ok", { ...RIGHT, same: true })).expect(not(one_owner))
  run wrong_shifted_run = start(SHORT).then(answerWith(0, "ok", { ...RIGHT, shifted: true })).then(answer(1, "ok"))
    .then(commit("answer")).expect(not(exact))
  run wrong_early_run = start(ALONE).then(answer(0, "ok")).then(answer(1, "ok")).then(all {
      cfg' = cfg, given' = given, held' = Set(), acked' = acked, tries' = tries, stored' = stored, told' = told,
      stopped' = stopped, claimed' = claimed, phase' = phase, err' = err, part' = part, cancelled' = cancelled,
      same_end, last' = last,
    }).then(commitWith("answer", { ...RIGHT, early: true })).expect(not(exact))
  run wrong_deaf_run = start(PLAIN).then(answerWith(0, "ok", { ...RIGHT, deaf: true })).expect(not(heard))
  run wrong_quiet_run = start(TAKEN).then(answer(0, "ok")).then(answer(1, "ok")).then(answer(2, "ok"))
    .then(commit("answer")).then(cleanWith({ ...RIGHT, quiet: true })).expect(not(honest))
  run wrong_loose_run = start(TAKEN).then(answer(0, "ok")).then(answer(1, "ok")).then(answer(2, "ok"))
    .then(commitWith("answer", { ...RIGHT, loose: true })).expect(not(earned))
}
