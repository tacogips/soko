// One call of download_file_parallel: workers claim parts, repeat a part after a temporary
// failure, and stop at the first final failure or when the caller cancels. A free worker
// claims at once, so a claim belongs to the step that made the worker free. Single requests
// (signature, waits, classes of failure) are the subject of s3.qnt.
module parallel {
  // All sizes are in units of the runner. The object has `total` units; `first` and `length`
  // are the wanted span, `ranged` says that the caller asked for it.
  type Cfg = { total: int, first: int, length: int, size: int, workers: int, ranged: bool, digest: str }
  // act: "init" | "answer" | "late" | "cancel" | "settle" | "rest"
  type Last = { act: str, part: int, kind: str }
  type Cause = { err: str, part: int, attempts: int, cancelled: bool, mismatch: bool }

  var cfg: Cfg
  var given: int           // first part that was not claimed
  var held: Set[int]       // parts whose request waits for an answer
  var finished: Set[int]
  var tries: int -> int    // requests sent for each part
  var stage: int -> int    // unit of the file -> unit of the object, NOTHING if not written
  var dest: int -> int     // the same for the destination, OLD everywhere before publication
  var stopped: bool
  var claimed: int         // `given` when the download was stopped
  var phase: str           // "running" | "done"
  var cause: Cause         // the first cause; what the caller is told when phase is "done"
  var last: Last

  pure val NOTHING = 0 - 1
  pure val OLD = 0 - 2
  pure val RETRIES = 1
  pure val UNITS = 0.to(5)
  pure val PARTS = 0.to(2)
  pure val OK: Cause = { err: "", part: 0, attempts: 0, cancelled: false, mismatch: false }
  pure val CANCELLED: Cause = { err: "Invalid_Input", part: 0, attempts: 0, cancelled: true, mismatch: false }
  pure val CFGS = Set(
    { total: 5, first: 0, length: 5, size: 2, workers: 2, ranged: false, digest: "none" },
    { total: 6, first: 0, length: 6, size: 2, workers: 3, ranged: false, digest: "right" },
    { total: 8, first: 1, length: 6, size: 2, workers: 1, ranged: true, digest: "none" },
    { total: 8, first: 3, length: 5, size: 2, workers: 2, ranged: true, digest: "right" },
    { total: 8, first: 5, length: 3, size: 2, workers: 3, ranged: true, digest: "wrong" })
  // ok: the whole part. busy: 503. cut: one unit, then the connection is lost.
  // changed: 412. other: 206 with another tag. ignored: 200 with the whole object.
  pure val KINDS = Set("ok", "busy", "cut", "changed", "other", "ignored")

  pure def min(a: int, b: int): int = if (a < b) a else b
  pure def parts(c: Cfg): int = (c.length + c.size - 1) / c.size
  // Units of the file that belong to part p.
  pure def units(c: Cfg, p: int): Set[int] = UNITS.filter(u => u >= p * c.size and u < min((p + 1) * c.size, c.length))
  pure def finalError(kind: str): str =
    if (kind == "busy" or kind == "cut") "Unavailable"
    else if (kind == "ignored") "Invalid_Response" else "Precondition_Failed"

  // ---- the client's rules, parameters so that wrong ones can be tried --------------

  type Rules = {
    again: bool,     // a free worker claims although the download was stopped
    same: bool,      // a claim does not move `given`
    absolute: bool,  // a part is written at its place in the object, not in the file
    early: bool,     // publish with a part missing
    hidden: bool,    // a worker that gives up tells nobody
  }
  pure val RIGHT: Rules = { again: false, same: false, absolute: false, early: false, hidden: false }

  // ---- actions ----------------------------------------------------------------------

  action start(c: Cfg): bool = {
    val n = min(c.workers, parts(c))
    all {
      cfg' = c, given' = n, held' = 0.to(n - 1), finished' = Set(),
      tries' = PARTS.mapBy(p => if (p < n) 1 else 0),
      stage' = UNITS.mapBy(u => NOTHING), dest' = UNITS.mapBy(u => OLD),
      stopped' = false, claimed' = 0, phase' = "running", cause' = OK,
      last' = { act: "init", part: 0, kind: "" },
    }
  }

  action init = {
    nondet c = CFGS.oneOf()
    start(c)
  }

  action answerWith(p: int, kind: str, r: Rules): bool = {
    val temporary = kind == "busy" or kind == "cut"
    val repeat = temporary and tries.get(p) <= RETRIES
    val gives_up = kind != "ok" and not(repeat)
    val free = kind == "ok" or (gives_up and r.again)
    val stops = gives_up and not(r.hidden)
    val claims = free and given < parts(cfg)
    val got = if (kind == "ok") units(cfg, p) else if (kind == "cut") Set(p * cfg.size) else Set()
    val shift = if (r.absolute) cfg.first else 0
    all {
      phase == "running", not(stopped), held.contains(p),
      cfg' = cfg,
      given' = if (claims and not(r.same)) given + 1 else given,
      held' = (if (repeat) held else held.exclude(Set(p))).union(if (claims) Set(given) else Set()),
      finished' = if (kind == "ok") finished.union(Set(p)) else finished,
      tries' = PARTS.mapBy(i => tries.get(i) +
        (if ((repeat and i == p) or (claims and i == given)) 1 else 0)),
      stage' = UNITS.mapBy(u => if (got.contains(u - shift)) cfg.first + u - shift else stage.get(u)),
      dest' = dest,
      stopped' = stops,
      claimed' = if (stops) given else claimed,
      phase' = phase,
      cause' = if (stops) { ...OK, err: finalError(kind), part: p + 1, attempts: tries.get(p) } else cause,
      last' = { act: "answer", part: p, kind: kind },
    }
  }
  action answer(p: int, kind: str): bool = answerWith(p, kind, RIGHT)

  // An answer after the stop: nothing is written and the worker ends.
  action late(p: int): bool = all {
    phase == "running", stopped, held.contains(p),
    cfg' = cfg, given' = given, held' = held.exclude(Set(p)), finished' = finished, tries' = tries,
    stage' = stage, dest' = dest, stopped' = stopped, claimed' = claimed, phase' = phase, cause' = cause,
    last' = { act: "late", part: p, kind: "" },
  }

  // Also after the last answer: the caller is asked once more before the publication.
  action cancel: bool = all {
    phase == "running", not(stopped),
    cfg' = cfg, given' = given, held' = held, finished' = finished, tries' = tries,
    stage' = stage, dest' = dest, stopped' = true, claimed' = given, phase' = phase, cause' = CANCELLED,
    last' = { act: "cancel", part: 0, kind: "" },
  }

  // All workers have been joined: judge the file.
  action settleWith(r: Rules): bool = {
    val whole = finished.size() == parts(cfg) or (r.early and finished.size() + 1 == parts(cfg))
    val publish = not(stopped) and whole and cfg.digest != "wrong"
    all {
      phase == "running", held == Set(),
      cfg' = cfg, given' = given, held' = held, finished' = finished, tries' = tries, stage' = stage,
      dest' = if (publish) stage else dest,
      stopped' = stopped, claimed' = claimed, phase' = "done",
      cause' = if (stopped or publish) cause
        else { ...OK, err: "Invalid_Response", mismatch: whole },
      last' = { act: "settle", part: 0, kind: "" },
    }
  }
  action settle: bool = settleWith(RIGHT)

  action rest: bool = all {
    phase == "done",
    cfg' = cfg, given' = given, held' = held, finished' = finished, tries' = tries, stage' = stage,
    dest' = dest, stopped' = stopped, claimed' = claimed, phase' = phase, cause' = cause,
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
  action rests = {
    nondet p = PARTS.oneOf()
    late(p)
  }

  action step = any { answers, good, rests, cancel, settle, rest }

  // ---- invariants -------------------------------------------------------------------

  // P1, P3: what is published is exactly the span, each unit at its place.
  val exact = (phase == "done" and cause.err == "") implies
    UNITS.forall(u => dest.get(u) == (if (u < cfg.length) cfg.first + u else NOTHING))

  // P2: a part has one worker, and a finished part is not written again.
  val one_owner = and {
    held.intersect(finished) == Set(),
    held.size() <= cfg.workers,
    held.union(finished).forall(p => p < given),
    not(stopped) implies held.size() + finished.size() == given,
  }

  // P3: publication needs every part, no failure, and the right digest.
  val earned = dest.get(0) != OLD implies and {
    phase == "done", not(stopped), finished.size() == parts(cfg), cfg.digest != "wrong",
  }

  // P4: nothing starts after the stop, and the call ends without a worker.
  val quiet = and {
    stopped implies given == claimed,
    phase == "done" implies held == Set(),
  }

  // The caller learns of every failure and keeps the old file then.
  val honest = and {
    phase == "done" implies (dest.get(0) == OLD iff cause.err != ""),
    phase == "running" implies dest.get(0) == OLD,
    PARTS.forall(p => tries.get(p) <= RETRIES + 1),
  }

  val safe = and { exact, one_owner, earned, quiet, honest }

  // ---- runs -------------------------------------------------------------------------

  pure val PLAIN: Cfg = { total: 5, first: 0, length: 5, size: 2, workers: 2, ranged: false, digest: "none" }
  pure val WIDE: Cfg = { total: 6, first: 0, length: 6, size: 2, workers: 3, ranged: false, digest: "right" }
  pure val ALONE: Cfg = { total: 8, first: 1, length: 6, size: 2, workers: 1, ranged: true, digest: "none" }
  pure val TAIL: Cfg = { total: 8, first: 3, length: 5, size: 2, workers: 2, ranged: true, digest: "right" }
  pure val WRONG: Cfg = { total: 8, first: 5, length: 3, size: 2, workers: 3, ranged: true, digest: "wrong" }

  run whole_run = start(PLAIN).then(answer(1, "ok")).then(answer(2, "ok")).then(answer(0, "ok"))
    .then(settle).then(rest).expect(safe and cause == OK and dest.get(4) == 4)
  run backwards_run = start(WIDE).then(answer(2, "ok")).then(answer(1, "ok")).then(answer(0, "ok"))
    .then(settle).expect(safe and cause == OK)
  run range_run = start(TAIL).then(answer(0, "ok")).then(answer(2, "ok")).then(answer(1, "ok"))
    .then(settle).expect(safe and cause == OK and dest.get(0) == 3 and dest.get(4) == 7)
  run range_alone_run = start(ALONE).then(answer(0, "cut")).then(answer(0, "ok")).then(answer(1, "ok"))
    .then(answer(2, "busy")).then(answer(2, "ok")).then(settle).expect(safe and cause == OK and dest.get(5) == 6)
  run digest_run = start(WRONG).then(answer(1, "ok")).then(answer(0, "ok")).then(settle)
    .expect(safe and cause.mismatch)
  // Every byte is there except part 0, which gives up last.
  run exhausted_run = start(PLAIN).then(answer(1, "ok")).then(answer(2, "ok")).then(answer(0, "busy"))
    .then(answer(0, "cut")).then(settle)
    .expect(safe and cause.err == "Unavailable" and cause.part == 1 and cause.attempts == 2)
  run changed_run = start(PLAIN).then(answer(0, "ok")).then(answer(1, "changed")).then(late(2)).then(settle)
    .expect(safe and cause.err == "Precondition_Failed" and cause.part == 2)
  run other_run = start(TAIL).then(answer(0, "busy")).then(answer(1, "other")).then(late(0)).then(settle)
    .expect(safe and cause.err == "Precondition_Failed" and given == 2)
  run ignored_run = start(ALONE).then(answer(0, "ok")).then(answer(1, "ignored")).then(settle)
    .expect(safe and cause.err == "Invalid_Response" and not(cause.mismatch))
  run cancel_run = start(WIDE).then(answer(1, "ok")).then(cancel).then(late(2)).then(late(0)).then(settle)
    .expect(safe and cause.cancelled)
  run cancel_repeat_run = start(TAIL).then(answer(1, "cut")).then(cancel).then(late(1)).then(late(0)).then(settle)
    .expect(safe and cause.cancelled and given == 2)
  run cancel_last_run = start(WIDE).then(answer(0, "ok")).then(answer(1, "ok")).then(answer(2, "ok"))
    .then(cancel).then(settle).expect(safe and cause.cancelled)

  // Wrong rules: the named invariant must fail.
  run wrong_early_run = start(PLAIN).then(answer(0, "ok")).then(answer(1, "ok"))
    .then(answerWith(2, "changed", { ...RIGHT, hidden: true })).then(settleWith({ ...RIGHT, early: true }))
    .expect(not(earned) and not(exact))
  run wrong_again_run = start(PLAIN).then(answerWith(0, "changed", { ...RIGHT, again: true })).expect(not(quiet))
  run wrong_same_run = start(PLAIN).then(answerWith(0, "ok", { ...RIGHT, same: true })).expect(not(one_owner))
  run wrong_absolute_run = start(ALONE).then(answerWith(0, "ok", { ...RIGHT, absolute: true })).then(answer(1, "ok"))
    .then(answer(2, "ok")).then(settle).expect(not(exact))
}
