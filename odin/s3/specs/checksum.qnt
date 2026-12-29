// One read of an object whose SHA-256 the server may state, while others replace the object and the
// network damages bytes. A hash is modelled by the text that it is the hash of, so two texts have the
// same hash only if they are equal. Restarts themselves are the subject of restart.qnt, several
// workers that of parallel.qnt.
module checksum {
  // how: "bytes" is get_object_bytes, "file" download_file, "parts" download_file_parallel.
  // ask: "off" | "whole" | "range"; a range wants the second unit only, with the option set.
  // says: what the server states for version 0 and 1: "none" | "right" | "wrong" | "parts" | "bad".
  type Cfg = { how: str, ask: str, says0: str, says1: str, restarts: int }
  // act: "init" | "change" | "pin" | "answer" | "rest"
  type Last = { act: str, kind: str }
  type Out = { err: str, seen: str, differs: bool }

  var cfg: Cfg
  var server: int            // version that the server holds now
  var changes: int
  var pinned: int            // version of the last HEAD, or of the last answer for "bytes"
  var said: str              // what was stated for it, as the client keeps it
  var value: List[int]       // the text that the stated hash belongs to
  var stage: List[int]       // units received in this round
  var dest: List[int]        // the file, or the bytes that the caller got
  var tries: int             // cut answers for the piece that is wanted now
  var left: int              // restarts
  var misses: int            // comparisons that failed
  var phase: str             // "head" | "get" | "done"
  var out: Out
  var last: Last

  pure val NOTHING = 0 - 1
  pure val OLD = List(0 - 2)
  pure val RETRIES = 1
  pure val MAX_CHANGES = 2
  pure val OK: Out = { err: "", seen: "", differs: false }
  pure val KINDS = Set("ok", "cut", "damaged", "changed")
  pure val CFGS = tuples(Set("bytes", "file", "parts"), Set("off", "whole", "range"),
      Set("none", "right", "wrong", "parts", "bad"), Set("none", "right"), Set(0, 1))
    .map(((h, a, s, t, n)) => { how: h, ask: a, says0: s, says1: t, restarts: n })
    .filter(c => c.how != "bytes" or c.restarts == 0)

  pure def whole(v: int): List[int] = List(v * 10, v * 10 + 1)
  pure def wanted(c: Cfg, v: int): List[int] = if (c.ask == "range") List(v * 10 + 1) else whole(v)
  pure def states(c: Cfg, v: int): str = if (v == 0) c.says0 else c.says1
  pure def hashed(s: str, v: int): List[int] =
    if (s == "right") whole(v) else if (s == "wrong") List(900) else List()

  // ---- the client's rules, parameters so that wrong ones can be tried --------------

  type Rules = {
    stale: bool,      // a new round keeps the value of the first one
    unchecked: bool,  // a difference is not noticed
    trusting: bool,   // the hash of the parts counts as one of the object
    deaf: bool,       // what cannot be read counts as nothing
    again: bool,      // a difference repeats the request
  }
  pure val RIGHT: Rules = { stale: false, unchecked: false, trusting: false, deaf: false, again: false }

  pure def judge(c: Cfg, s: str, h: List[int], got: List[int], r: Rules): Out =
    if (c.ask != "whole") { ...OK, seen: "Not_Checked" }
    else if (s == "none" or (s == "bad" and r.deaf)) { ...OK, seen: "None_Sent" }
    else if (s == "bad") { ...OK, err: "Invalid_Response" }
    else if (s == "parts") { ...OK, seen: if (r.trusting) "Verified" else "Not_Whole" }
    else if (h == got or r.unchecked) { ...OK, seen: "Verified" }
    else { ...OK, err: "Invalid_Response", differs: true }

  // ---- actions ----------------------------------------------------------------------

  action start(c: Cfg): bool = all {
    cfg' = c, server' = 0, changes' = 0, pinned' = NOTHING, said' = "none", value' = List(),
    stage' = List(), dest' = OLD, tries' = 0, left' = c.restarts, misses' = 0,
    phase' = if (c.how == "bytes") "get" else "head", out' = OK, last' = { act: "init", kind: "" },
  }

  action init = {
    nondet c = CFGS.oneOf()
    start(c)
  }

  // Somebody replaces the object, at any time while the call runs.
  action change: bool = all {
    phase != "done", changes < MAX_CHANGES,
    cfg' = cfg, server' = 1 - server, changes' = changes + 1, pinned' = pinned, said' = said,
    value' = value, stage' = stage, dest' = dest, tries' = tries, left' = left, misses' = misses,
    phase' = phase, out' = out, last' = { act: "change", kind: "" },
  }

  // The HEAD of a round. What it states about the hash belongs to the version that it pins.
  action pinWith(r: Rules): bool = {
    val keeps = r.stale and pinned != NOTHING
    val s = states(cfg, server)
    val bad = cfg.ask == "whole" and s == "bad" and not(r.deaf) and not(keeps)
    all {
      phase == "head",
      cfg' = cfg, server' = server, changes' = changes, pinned' = server,
      said' = if (keeps) said else s,
      value' = if (keeps) value else hashed(s, server),
      stage' = List(), dest' = dest, tries' = 0, left' = left, misses' = misses,
      phase' = if (bad) "done" else "get",
      out' = if (bad) { ...OK, err: "Invalid_Response" } else out,
      last' = { act: "pin", kind: "" },
    }
  }
  action pin: bool = pinWith(RIGHT)

  // ok: the piece. damaged: its last unit has other bytes, and the length is right. cut: the
  // connection is lost before the end. changed: 412, which only a file download can get.
  action answerWith(kind: str, r: Rules): bool = {
    val alone = cfg.how == "bytes"
    val v = if (alone) server else pinned
    val s = if (alone) states(cfg, v) else said
    val h = if (alone) hashed(s, v) else value
    val all_units = wanted(cfg, v)
    val piece = if (cfg.how == "parts") List(all_units[stage.length()]) else all_units
    val came = kind == "ok" or kind == "damaged"
    val bytes = if (kind == "damaged") piece.replaceAt(piece.length() - 1, 500 + piece[piece.length() - 1]) else piece
    val filled = if (came) stage.concat(bytes) else stage
    val full = came and filled.length() == all_units.length()
    val verdict = judge(cfg, s, h, filled, r)
    val repeats = (kind == "cut" and tries < RETRIES) or (full and verdict.differs and r.again)
    val restarts = kind == "changed" and left > 0
    val fails = not(came) and not(repeats) and not(restarts)
    all {
      phase == "get",
      if (kind == "changed") (not(alone) and server != pinned) else (alone or server == pinned),
      cfg' = cfg, server' = server, changes' = changes, pinned' = v, said' = s, value' = h,
      stage' = if (restarts or repeats and cfg.how != "parts") List() else filled,
      dest' = if (full and verdict.err == "") filled else dest,
      tries' = if (kind == "cut" and repeats) tries + 1 else if (came or restarts) 0 else tries,
      left' = if (restarts) left - 1 else left,
      misses' = if (full and verdict.differs) misses + 1 else misses,
      phase' = if (restarts) "head" else if (fails or (full and not(repeats))) "done" else "get",
      out' = if (full and not(repeats)) verdict
        else if (fails) { ...OK, err: if (kind == "cut") "Unavailable" else "Precondition_Failed" }
        else out,
      last' = { act: "answer", kind: kind },
    }
  }
  action answer(kind: str): bool = answerWith(kind, RIGHT)

  action rest: bool = all {
    phase == "done",
    cfg' = cfg, server' = server, changes' = changes, pinned' = pinned, said' = said, value' = value,
    stage' = stage, dest' = dest, tries' = tries, left' = left, misses' = misses, phase' = phase,
    out' = out, last' = { act: "rest", kind: "" },
  }

  action answers = {
    nondet kind = KINDS.oneOf()
    answer(kind)
  }
  action step = any { change, pin, answers, answer("ok"), rest }

  // ---- invariants -------------------------------------------------------------------

  val good = phase == "done" and out.err == ""

  // X1: "verified" means the bytes of the object, as the server states them for that version.
  val verified_is_true = out.seen == "Verified" implies
    (cfg.ask == "whole" and states(cfg, pinned) == "right" and dest == whole(pinned))

  // X2: bytes that differ from the stated hash are never given, and end the call at once.
  val mismatch_is_final = and {
    misses <= 1,
    misses == 1 implies (phase == "done" and out.differs and out.err == "Invalid_Response"),
    (good and cfg.ask == "whole" and states(cfg, pinned).in(Set("right", "wrong"))) implies out.seen == "Verified",
  }

  // X3: the caller learns why nothing was compared, and is never told less than the server said.
  val honest = and {
    out.seen == "None_Sent" implies states(cfg, pinned) == "none",
    out.seen == "Not_Whole" implies states(cfg, pinned) == "parts",
    good implies (out.seen == "Not_Checked" iff cfg.ask != "whole"),
    (phase == "done" and cfg.ask != "whole") implies not(out.err == "Invalid_Response"),
  }

  // X4: the old file stays unless the call succeeds.
  val kept = (dest == OLD) iff not(good)

  val safe = and { verified_is_true, mismatch_is_final, honest, kept }

  // ---- runs -------------------------------------------------------------------------

  pure def call(how: str, says0: str, restarts: int): Cfg =
    { how: how, ask: "whole", says0: says0, says1: "right", restarts: restarts }

  run bytes_run = start(call("bytes", "right", 0)).then(answer("cut")).then(answer("ok")).then(rest)
    .expect(safe and out == { ...OK, seen: "Verified" })
  run file_run = start(call("file", "right", 0)).then(pin).then(answer("cut")).then(answer("ok"))
    .expect(safe and out.seen == "Verified" and dest == whole(0))
  run parts_run = start(call("parts", "right", 0)).then(pin).then(answer("ok")).then(answer("cut"))
    .then(answer("ok")).expect(safe and out.seen == "Verified" and dest == whole(0))
  run damaged_bytes_run = start(call("bytes", "right", 0)).then(answer("damaged")).then(rest)
    .expect(safe and out.differs and dest == OLD)
  run damaged_file_run = start(call("file", "right", 1)).then(pin).then(answer("damaged"))
    .expect(safe and out.differs and left == 1)
  run damaged_part_run = start(call("parts", "right", 0)).then(pin).then(answer("damaged")).then(answer("ok"))
    .expect(safe and out.differs)
  run wrong_value_run = start(call("file", "wrong", 0)).then(pin).then(answer("ok")).expect(safe and out.differs)
  run none_run = start(call("parts", "none", 0)).then(pin).then(answer("ok")).then(answer("ok"))
    .expect(safe and out.seen == "None_Sent")
  run composite_run = start(call("bytes", "parts", 0)).then(answer("ok")).expect(safe and out.seen == "Not_Whole")
  run composite_file_run = start(call("file", "parts", 0)).then(pin).then(answer("ok"))
    .expect(safe and out.seen == "Not_Whole")
  run bad_head_run = start(call("parts", "bad", 0)).then(pin).then(rest)
    .expect(safe and out == { ...OK, err: "Invalid_Response" })
  run bad_bytes_run = start(call("bytes", "bad", 0)).then(answer("ok"))
    .expect(safe and out == { ...OK, err: "Invalid_Response" })
  run off_run = start({ ...call("file", "bad", 0), ask: "off" }).then(pin).then(answer("damaged"))
    .expect(safe and out.seen == "Not_Checked")
  run range_run = start({ ...call("parts", "wrong", 0), ask: "range" }).then(pin).then(answer("ok"))
    .expect(safe and out.seen == "Not_Checked" and dest == List(1))
  // The value of the first round is not used for the second version.
  run changed_run = start(call("parts", "right", 1)).then(pin).then(answer("ok")).then(change)
    .then(answer("changed")).then(pin).then(answer("ok")).then(answer("ok"))
    .expect(safe and out.seen == "Verified" and dest == whole(1))
  run spent_run = start(call("file", "right", 0)).then(pin).then(change).then(answer("changed"))
    .expect(safe and out.err == "Precondition_Failed")
  run during_run = start(call("bytes", "none", 0)).then(answer("cut")).then(change).then(answer("ok"))
    .expect(safe and out.seen == "Verified" and dest == whole(1))
  run lost_run = start(call("bytes", "right", 0)).then(answer("cut")).then(answer("cut"))
    .expect(safe and out.err == "Unavailable")

  // Wrong rules: the named invariant must fail.
  run wrong_stale_run = start(call("file", "none", 1)).then(pin).then(change).then(answer("changed"))
    .then(pinWith({ ...RIGHT, stale: true })).then(answer("ok")).expect(not(honest))
  run wrong_unchecked_run = start(call("file", "right", 0)).then(pin)
    .then(answerWith("damaged", { ...RIGHT, unchecked: true })).expect(not(verified_is_true))
  run wrong_trusting_run = start(call("bytes", "parts", 0))
    .then(answerWith("ok", { ...RIGHT, trusting: true })).expect(not(verified_is_true))
  run wrong_deaf_run = start(call("bytes", "bad", 0))
    .then(answerWith("ok", { ...RIGHT, deaf: true })).expect(not(honest))
  run wrong_again_run = start(call("file", "right", 0)).then(pin)
    .then(answerWith("damaged", { ...RIGHT, again: true })).expect(not(mismatch_is_final))
}
