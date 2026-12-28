// One call of download_file or download_file_parallel while others replace the object. A
// changed object ends a round; the next round begins with a new HEAD and an empty stage, as
// long as restarts are left. Pieces are fetched in order, by one worker: several workers are
// the subject of parallel.qnt, waits and signatures that of s3.qnt.
module restart {
  // how: "file" is download_file, "parts" download_file_parallel. The call wants the units from
  // `first` to the end of the object, whichever version it is: 0 asks for no range.
  // jammed: removing a stage fails.
  type Cfg = { how: str, first: int, restarts: int, jammed: bool }
  // act: "init" | "change" | "pin" | "answer" | "rest"
  type Last = { act: str, version: int, kind: str }
  type Cause = { err: str, part: int, dirty: bool }

  var cfg: Cfg
  var server: int          // version that the server holds now
  var changes: int
  var pinned: int          // version of the last HEAD, NOTHING before the first
  var piece: int           // piece that is wanted next in this round
  var tries: int           // requests of this piece that were cut
  var stage: int -> int    // unit of the file -> mark, NOTHING if not written
  var dest: int -> int     // the same for the destination, OLD everywhere before publication
  var left: int
  var used: int
  var heads: int
  var phase: str           // "head" | "get" | "done"
  var cause: Cause
  var last: Last

  pure val NOTHING = 0 - 1
  pure val OLD = 0 - 2
  pure val RETRIES = 1
  pure val SIZE = 2        // units of a part; what is not longer is one GET
  pure val MAX_CHANGES = 4
  pure val VERSIONS = 0.to(2)
  pure val UNITS = 0.to(4)
  pure val OK: Cause = { err: "", part: 0, dirty: false }
  pure val EMPTY = UNITS.mapBy(u => NOTHING)
  pure val CFGS = Set(
    { how: "file", first: 0, restarts: 0, jammed: false },
    { how: "file", first: 0, restarts: 2, jammed: false },
    { how: "file", first: 2, restarts: 1, jammed: false },
    { how: "file", first: 0, restarts: 1, jammed: true },
    { how: "parts", first: 0, restarts: 0, jammed: false },
    { how: "parts", first: 0, restarts: 2, jammed: false },
    { how: "parts", first: 2, restarts: 2, jammed: false },
    { how: "parts", first: 0, restarts: 1, jammed: true })
  // ok: the whole piece. cut: one unit, then the connection is lost. missing: 404.
  // changed: 412. other: a success with the tag of another version.
  pure val KINDS = Set("ok", "cut", "missing", "changed", "other")

  // The versions differ in length, so a new round may need other pieces, or have no range.
  pure def len(v: int): int = if (v == 0) 5 else if (v == 1) 2 else 3
  pure def mark(v: int, unit: int): int = v * 10 + unit
  pure def min(a: int, b: int): int = if (a < b) a else b
  pure def wanted(c: Cfg, v: int): int = len(v) - c.first
  pure def cutUp(c: Cfg, v: int): bool = c.how == "parts" and wanted(c, v) > SIZE
  pure def pieces(c: Cfg, v: int): int = if (cutUp(c, v)) (wanted(c, v) + SIZE - 1) / SIZE else 1
  pure def firstOf(c: Cfg, v: int, p: int): int = if (cutUp(c, v)) p * SIZE else 0
  pure def endOf(c: Cfg, v: int, p: int): int = if (cutUp(c, v)) min((p + 1) * SIZE, wanted(c, v)) else wanted(c, v)
  // The right file for version v.
  pure def file(c: Cfg, v: int): int -> int =
    UNITS.mapBy(u => if (u < wanted(c, v)) mark(v, c.first + u) else NOTHING)

  // ---- the client's rules, parameters so that wrong ones can be tried --------------

  type Rules = {
    kept: bool,     // a new round goes on with the old stage
    free: bool,     // a restart costs nothing
    every: bool,    // every final failure restarts, not only a change
    blind: bool,    // the tag of the answer is not looked at
  }
  pure val RIGHT: Rules = { kept: false, free: false, every: false, blind: false }

  // ---- actions ----------------------------------------------------------------------

  action start(c: Cfg): bool = all {
    cfg' = c, server' = 0, changes' = 0, pinned' = NOTHING, piece' = 0, tries' = 0,
    stage' = EMPTY, dest' = UNITS.mapBy(u => OLD), left' = c.restarts, used' = 0, heads' = 0,
    phase' = "head", cause' = OK, last' = { act: "init", version: 0, kind: "" },
  }

  action init = {
    nondet c = CFGS.oneOf()
    start(c)
  }

  // Somebody replaces the object, at any time while the call runs.
  action change(v: int): bool = all {
    phase != "done", v != server, changes < MAX_CHANGES,
    cfg' = cfg, server' = v, changes' = changes + 1, pinned' = pinned, piece' = piece, tries' = tries,
    stage' = stage, dest' = dest, left' = left, used' = used, heads' = heads, phase' = phase,
    cause' = cause, last' = { act: "change", version: v, kind: "" },
  }

  action pin: bool = {
    val fits = wanted(cfg, server) > 0
    all {
      phase == "head",
      cfg' = cfg, server' = server, changes' = changes, pinned' = server, piece' = 0, tries' = 0,
      stage' = stage, dest' = dest, left' = left, used' = used, heads' = heads + 1,
      phase' = if (fits) "get" else "done",
      cause' = if (fits) cause else { ...OK, err: "Invalid_Range" },
      last' = { act: "pin", version: server, kind: "" },
    }
  }

  action answerWith(kind: str, r: Rules): bool = {
    val changed = kind == "changed" or (kind == "other" and not(r.blind))
    val takes = kind == "ok" or (kind == "other" and r.blind)
    val first = firstOf(cfg, pinned, piece)
    val got = if (takes) UNITS.filter(u => u >= first and u < endOf(cfg, pinned, piece))
      else if (kind == "cut") Set(first) else Set()
    val written = UNITS.mapBy(u => if (got.contains(u)) mark(server, cfg.first + u) else stage.get(u))
    // One GET that is repeated needs a new stage, so a jammed one ends the call.
    val repeats = kind == "cut" and tries < RETRIES and (not(cfg.jammed) or cutUp(cfg, pinned))
    val publish = takes and piece + 1 == pieces(cfg, pinned)
    val fails = not(takes) and not(repeats)
    val again = fails and (changed or r.every) and left > 0 and not(cfg.jammed)
    all {
      phase == "get",
      if (kind == "ok" or kind == "cut") server == pinned
      else if (kind == "missing") true else server != pinned,
      cfg' = cfg, server' = server, changes' = changes, pinned' = pinned,
      piece' = if (again) 0 else if (takes and not(publish)) piece + 1 else piece,
      tries' = if (repeats) tries + 1 else if (again or (takes and not(publish))) 0 else tries,
      stage' = if (again and not(r.kept)) EMPTY else written,
      dest' = if (publish) written else dest,
      left' = if (again and not(r.free)) left - 1 else left,
      used' = if (again) used + 1 else used,
      heads' = heads,
      phase' = if (again) "head" else if (publish or fails) "done" else "get",
      cause' = if (fails and not(again)) {
          err: if (changed) "Precondition_Failed" else if (kind == "cut") "Unavailable" else "Not_Found_Object",
          part: if (cutUp(cfg, pinned)) piece + 1 else 0,
          dirty: cfg.jammed,
        } else cause,
      last' = { act: "answer", version: pinned, kind: kind },
    }
  }
  action answer(kind: str): bool = answerWith(kind, RIGHT)

  action rest: bool = all {
    phase == "done",
    cfg' = cfg, server' = server, changes' = changes, pinned' = pinned, piece' = piece, tries' = tries,
    stage' = stage, dest' = dest, left' = left, used' = used, heads' = heads, phase' = phase,
    cause' = cause, last' = { act: "rest", version: 0, kind: "" },
  }

  action changing = {
    nondet v = VERSIONS.oneOf()
    change(v)
  }
  action answers = {
    nondet kind = KINDS.oneOf()
    answer(kind)
  }

  action step = any { changing, pin, answers, answer("ok"), rest }

  // ---- invariants -------------------------------------------------------------------

  // R1: the stage never mixes versions, and what is published is the whole file of one.
  val one_version = and {
    phase == "get" implies UNITS.forall(u => stage.get(u) == NOTHING or stage.get(u) == file(cfg, pinned).get(u)),
    (phase == "done" and cause.err == "") implies dest == file(cfg, pinned),
  }

  // R2: a finite number of rounds, one HEAD for each, and each new one needs a change.
  val bounded = and {
    used + left == cfg.restarts,
    heads == used + (if (phase == "head") 0 else 1),
    used <= changes,
  }

  // The caller learns of a failure and keeps the old file then. A change is reported only when
  // no restart was allowed any more.
  val honest = and {
    phase != "done" implies (dest.get(0) == OLD and cause == OK),
    phase == "done" implies (dest.get(0) == OLD iff cause.err != ""),
    cause.err == "Precondition_Failed" implies (left == 0 or cause.dirty),
  }

  val safe = and { one_version, bounded, honest }

  // ---- runs -------------------------------------------------------------------------

  pure def call(how: str, first: int, restarts: int): Cfg =
    { how: how, first: first, restarts: restarts, jammed: false }

  run calm_run = start(call("file", 0, 2)).then(pin).then(answer("cut")).then(answer("ok")).then(rest)
    .expect(safe and cause == OK and used == 0)
  run off_run = start(call("parts", 0, 0)).then(pin).then(answer("ok")).then(change(1)).then(answer("changed"))
    .expect(safe and cause == { err: "Precondition_Failed", part: 2, dirty: false } and used == 0)
  run file_run = start(call("file", 0, 2)).then(pin).then(answer("cut")).then(change(1)).then(answer("other"))
    .then(pin).then(answer("ok")).expect(safe and cause == OK and used == 1 and dest.get(2) == NOTHING)
  // Three parts, then one GET, then two parts.
  run shapes_run = start(call("parts", 0, 2)).then(pin).then(answer("ok")).then(answer("ok")).then(change(1))
    .then(answer("changed")).then(pin).then(change(2)).then(answer("changed")).then(pin).then(answer("ok"))
    .then(answer("ok")).expect(safe and cause == OK and used == 2 and dest.get(2) == 22)
  run range_run = start(call("parts", 2, 2)).then(pin).then(answer("ok")).then(change(2)).then(answer("other"))
    .then(pin).then(answer("ok")).expect(safe and cause == OK and dest.get(0) == 22 and dest.get(1) == NOTHING)
  run no_range_run = start(call("file", 2, 1)).then(pin).then(change(1)).then(answer("changed")).then(pin)
    .expect(safe and cause.err == "Invalid_Range" and used == 1)
  // The object returns to the first version while the HEAD is on its way.
  run back_run = start(call("parts", 0, 2)).then(pin).then(answer("ok")).then(change(2)).then(answer("changed"))
    .then(change(0)).then(pin).then(answer("ok")).then(answer("ok")).then(answer("ok"))
    .expect(safe and cause == OK and used == 1)
  run spent_run = start(call("file", 0, 2)).then(pin).then(change(1)).then(answer("changed")).then(pin)
    .then(change(0)).then(answer("changed")).then(pin).then(change(2)).then(answer("changed"))
    .expect(safe and cause.err == "Precondition_Failed" and left == 0 and heads == 3)
  run missing_run = start(call("parts", 0, 2)).then(pin).then(answer("ok")).then(change(1)).then(answer("missing"))
    .expect(safe and cause == { err: "Not_Found_Object", part: 2, dirty: false } and left == 2)
  run lost_run = start(call("parts", 2, 2)).then(pin).then(answer("cut")).then(answer("cut"))
    .expect(safe and cause == { err: "Unavailable", part: 1, dirty: false } and left == 2)
  run jammed_run = start({ ...call("parts", 0, 1), jammed: true }).then(pin).then(change(2)).then(answer("changed"))
    .expect(safe and cause.dirty and left == 1)
  run jammed_cut_run = start({ ...call("file", 0, 1), jammed: true }).then(pin).then(answer("cut"))
    .expect(safe and cause == { err: "Unavailable", part: 0, dirty: true })

  // Wrong rules: the named invariant must fail.
  run wrong_kept_run = start(call("parts", 0, 2)).then(pin).then(answer("ok")).then(answer("ok")).then(change(1))
    .then(answerWith("changed", { ...RIGHT, kept: true })).then(pin).then(answer("ok")).expect(not(one_version))
  run wrong_free_run = start(call("file", 0, 2)).then(pin).then(change(1))
    .then(answerWith("changed", { ...RIGHT, free: true })).expect(not(bounded))
  run wrong_every_run = start(call("file", 0, 2)).then(pin)
    .then(answerWith("missing", { ...RIGHT, every: true })).expect(not(bounded))
  run wrong_blind_run = start(call("parts", 0, 2)).then(pin).then(answer("ok")).then(change(2))
    .then(answerWith("other", { ...RIGHT, blind: true })).expect(not(one_version))
}
