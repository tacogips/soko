// One call of get_object_stream: the caller hears about the object once (`told`), then gets its
// pieces (`heard`). An answer is several steps, so that the replay can compare the caller's side
// after each piece. The rules of the client are stated here on their own and are compared with
// the shipped client by odin/s3/replay_stream.
module stream {
  // kind: "whole" (three pieces) | "range" (the last two of three) | "unsized" (three pieces, the
  // answer states no length) | "empty" (no piece).
  type Cfg = { kind: str, retries: int }
  type Piece = { v: int, i: int }
  // how: a member of REFUSALS or BREAKS, or "". say: what the caller answers, "go" | "stop" |
  // "refuse" (it stops when it is told about the object, before the first piece), or "".
  type Last = { act: str, how: str, say: str }

  var cfg: Cfg
  var tries: int          // exchanges so far
  var wait: int           // sleep after the last exchange, 0 when none
  var status: int         // of the last answer, 0 when none arrived
  var version: int        // of the object that is being sent, 0 when none
  var sent: int           // pieces of this answer that arrived
  var told: List[int]     // versions that the caller was told about
  var tellTry: int        // the exchange in which it was told
  var heard: List[Piece]  // pieces that the caller got
  var phase: str          // "idle" | "body" | "done"
  var err: str
  var cancelled: bool
  var last: Last

  pure val REFUSALS = Set("dial", "trust", "busy", "gone", "changed", "same", "other", "large")
  pure val BREAKS = Set("cut", "garbled")

  // ---- the environment ----------------------------------------------------------

  pure def first(k: str): int = if (k == "range") 1 else 0
  pure def pieces(k: str): int = if (k == "empty") 0 else if (k == "range") 2 else 3
  pure def okStatus(k: str): int = if (k == "range") 206 else 200

  // "other": a success that does not fit the request. "large": a stated length above the limit.
  pure def statusOf(k: str, how: str): int =
    if (how == "busy") 503
    else if (how == "gone") 404
    else if (how == "changed") 412
    else if (how == "same") 304
    else if (how == "other") (if (k == "range") 200 else 206)
    else if (how == "large") okStatus(k)
    else 0

  // ---- the client's rules -------------------------------------------------------

  pure def temporary(how: str): bool = how == "dial" or how == "busy" or how == "cut"
  pure def waitMs(n: int): int = 50 * 2^n

  // left: repeats still allowed. begun: the caller has been told about an object.
  pure def again(how: str, left: int, begun: bool): bool = temporary(how) and left > 0 and not(begun)

  // The end of an answer that the transport calls whole.
  pure def endError(k: str, n: int): str =
    if (k != "unsized" and n != pieces(k)) "Invalid_Response" else ""

  pure def errorOf(how: str): str =
    if (how == "trust") "Tls_Validation"
    else if (how == "gone") "Not_Found_Object"
    else if (how == "changed") "Precondition_Failed"
    else if (how == "same") "Not_Modified"
    else if (how == "other" or how == "garbled") "Invalid_Response"
    else if (how == "large") "Limit"
    else "Unavailable"

  // ---- actions ------------------------------------------------------------------

  action start(c: Cfg): bool = all {
    cfg' = c, tries' = 0, wait' = 0, status' = 0, version' = 0, sent' = 0, told' = [],
    tellTry' = 0, heard' = [], phase' = "idle", err' = "", cancelled' = false,
    last' = { act: "init", how: "", say: "" },
  }

  action init = {
    nondet k = Set("whole", "range", "unsized", "empty").oneOf()
    nondet r = Set(0, 1, 2).oneOf()
    start({ kind: k, retries: r })
  }

  // An exchange that ends before the client accepts an answer.
  action refuse(how: str): bool = {
    val rep = again(how, cfg.retries - tries, told != [])
    all {
      phase == "idle",
      how == "large" implies cfg.kind.in(Set("whole", "range")),
      cfg' = cfg, tries' = tries + 1,
      wait' = if (rep) waitMs(tries) else 0,
      status' = statusOf(cfg.kind, how), version' = 0, sent' = 0,
      told' = told, tellTry' = tellTry, heard' = heard,
      phase' = if (rep) "idle" else "done",
      err' = if (rep) "" else errorOf(how),
      cancelled' = false,
      last' = { act: "refuse", how: how, say: "" },
    }
  }

  // The head fits. early: tell the caller now (a wrong rule: this attempt may still be repeated).
  action acceptWith(v: int, early: bool): bool = all {
    phase == "idle",
    cfg' = cfg, tries' = tries + 1, wait' = 0, status' = okStatus(cfg.kind), version' = v, sent' = 0,
    told' = if (early) told.append(v) else told,
    tellTry' = if (early) tries + 1 else tellTry,
    heard' = heard, phase' = "body", err' = "", cancelled' = false,
    last' = { act: "accept", how: "", say: "" },
  }

  // One piece arrives. heeds: a caller that stops gets nothing more.
  action pieceWith(say: str, heeds: bool): bool = all {
    phase == "body",
    sent < pieces(cfg.kind),
    say == "refuse" implies told == [],
    cfg' = cfg, tries' = tries, wait' = 0, status' = status, version' = version,
    sent' = sent + 1,
    told' = if (told == []) [version] else told,
    tellTry' = if (told == []) tries else tellTry,
    heard' = if (say == "refuse") heard
      else heard.append({ v: version, i: first(cfg.kind) + sent }),
    phase' = if (say != "go" and heeds) "done" else "body",
    err' = if (say != "go" and heeds) "Invalid_Input" else "",
    cancelled' = (say != "go"),
    last' = { act: "piece", how: "", say: say },
  }

  // The answer breaks off, also after the last piece. rep decides about a repeat.
  action breakWith(how: str, rep: (str, int, bool) => bool): bool = {
    val more = rep(how, cfg.retries - (tries - 1), told != [])
    all {
      phase == "body",
      cfg' = cfg, tries' = tries,
      wait' = if (more) waitMs(tries - 1) else 0,
      status' = status, version' = 0, sent' = 0,
      told' = told, tellTry' = tellTry, heard' = heard,
      phase' = if (more) "idle" else "done",
      err' = if (more) "" else errorOf(how),
      cancelled' = false,
      last' = { act: "break", how: how, say: "" },
    }
  }

  // The transport says that the answer is whole. A caller that was not told yet, because there
  // was no piece, is told now, and only of an answer that is accepted.
  action endWith(say: str, check: (str, int) => str): bool = {
    val e = check(cfg.kind, sent)
    val telling = told == [] and e == ""
    all {
      phase == "body",
      say.in(Set("go", "refuse")),
      say == "refuse" implies telling,
      cfg' = cfg, tries' = tries, wait' = 0, status' = status, version' = version, sent' = sent,
      told' = if (telling) [version] else told,
      tellTry' = if (telling) tries else tellTry,
      heard' = heard,
      phase' = "done",
      err' = if (say == "refuse") "Invalid_Input" else e,
      cancelled' = (say == "refuse"),
      last' = { act: "end", how: "", say: say },
    }
  }

  action rest = all {
    phase == "done",
    cfg' = cfg, tries' = tries, wait' = wait, status' = status, version' = version, sent' = sent,
    told' = told, tellTry' = tellTry, heard' = heard, phase' = phase, err' = err,
    cancelled' = cancelled, last' = { act: "rest", how: "", say: "" },
  }

  action accept(v: int): bool = acceptWith(v, false)
  action piece(say: str): bool = pieceWith(say, true)
  action break(how: str): bool = breakWith(how, again)
  action end(say: str): bool = endWith(say, endError)

  action step = {
    nondet no = REFUSALS.oneOf()
    nondet v = Set(1, 2).oneOf()
    nondet say = Set("go", "stop", "refuse").oneOf()
    nondet how = BREAKS.oneOf()
    any { refuse(no), accept(v), piece(say), break(how), end(say), rest }
  }

  // ---- invariants ---------------------------------------------------------------

  // S1: the caller has a prefix of what it asked for, in order, of the one object it was told of.
  val one_object = and {
    told.length() <= 1,
    heard != [] implies told != [],
    heard.indices().forall(i => heard[i] == { v: told[0], i: first(cfg.kind) + i }),
  }

  // S2: success means that the caller was told and has every piece that the server stated.
  val whole_object = (phase == "done" and err == "") implies and {
    told != [],
    cfg.kind != "unsized" implies heard.length() == pieces(cfg.kind),
    heard.length() == sent,
  }

  // S3: the exchange that told the caller is the last one.
  val no_more = told != [] implies (tries == tellTry and wait == 0)

  // S4: a caller that stops hears nothing more, and the call ends with that as its reason.
  val stop_is_heeded = cancelled implies (phase == "done" and err == "Invalid_Input")

  val bounded = and {
    tries <= cfg.retries + 1,
    wait != 0 implies (tries >= 1 and wait == waitMs(tries - 1)),
  }

  val safe = and { one_object, whole_object, no_more, stop_is_heeded, bounded }

  // ---- runs ---------------------------------------------------------------------

  pure def C(k: str, r: int): Cfg = { kind: k, retries: r }

  run whole_run = start(C("whole", 1)).then(refuse("busy")).then(accept(1))
    .then(3.reps(_ => piece("go"))).then(end("go"))
    .expect(safe and err == "" and heard.length() == 3 and tries == 2)

  // The first answer broke before its first piece, and the object was replaced meanwhile.
  run fresh_run = start(C("whole", 2)).then(accept(1)).then(break("cut")).then(accept(2))
    .then(3.reps(_ => piece("go"))).then(end("go"))
    .expect(safe and err == "" and told == [2] and tries == 2)

  run cut_run = start(C("whole", 2)).then(accept(1)).then(piece("go")).then(break("cut"))
    .expect(safe and err == "Unavailable" and heard.length() == 1 and tries == 1)

  run cut_last_run = start(C("whole", 2)).then(accept(1)).then(3.reps(_ => piece("go")))
    .then(break("cut"))
    .expect(safe and err == "Unavailable" and heard.length() == 3)

  run spent_run = start(C("whole", 1)).then(accept(1)).then(break("cut")).then(refuse("dial"))
    .expect(safe and err == "Unavailable" and told == [] and tries == 2)

  run garbled_run = start(C("whole", 2)).then(accept(1)).then(piece("go")).then(break("garbled"))
    .expect(safe and err == "Invalid_Response" and heard.length() == 1)

  run garbled_early_run = start(C("whole", 2)).then(accept(1)).then(break("garbled"))
    .expect(safe and err == "Invalid_Response" and told == [] and tries == 1)

  run short_run = start(C("whole", 2)).then(accept(1)).then(2.reps(_ => piece("go"))).then(end("go"))
    .expect(safe and err == "Invalid_Response" and heard.length() == 2)

  run large_run = start(C("whole", 2)).then(refuse("large"))
    .expect(safe and err == "Limit" and tries == 1)

  run range_run = start(C("range", 0)).then(accept(1)).then(2.reps(_ => piece("go"))).then(end("go"))
    .expect(safe and err == "" and heard == [{ v: 1, i: 1 }, { v: 1, i: 2 }])

  run range_other_run = start(C("range", 2)).then(refuse("other"))
    .expect(safe and err == "Invalid_Response" and tries == 1)

  run changed_run = start(C("range", 2)).then(accept(1)).then(break("cut")).then(refuse("changed"))
    .expect(safe and err == "Precondition_Failed" and tries == 2)

  run gone_run = start(C("whole", 2)).then(refuse("gone")).then(rest)
    .expect(safe and err == "Not_Found_Object")

  run same_run = start(C("whole", 2)).then(refuse("same"))
    .expect(safe and err == "Not_Modified" and told == [])

  run trust_run = start(C("range", 2)).then(refuse("dial")).then(refuse("trust"))
    .expect(safe and err == "Tls_Validation" and tries == 2)

  run stop_run = start(C("whole", 2)).then(accept(1)).then(piece("go")).then(piece("stop"))
    .expect(safe and cancelled and heard.length() == 2)

  run stop_last_run = start(C("range", 0)).then(accept(2)).then(piece("go")).then(piece("stop"))
    .expect(safe and cancelled and heard.length() == 2)

  run refuse_run = start(C("whole", 2)).then(accept(1)).then(piece("refuse"))
    .expect(safe and cancelled and heard == [] and told == [1])

  run unsized_run = start(C("unsized", 0)).then(accept(1)).then(3.reps(_ => piece("go"))).then(end("go"))
    .expect(safe and err == "" and heard.length() == 3)

  run empty_run = start(C("empty", 1)).then(accept(1)).then(break("cut")).then(accept(2)).then(end("go"))
    .expect(safe and err == "" and told == [2] and heard == [])

  run empty_refuse_run = start(C("empty", 1)).then(accept(1)).then(end("refuse"))
    .expect(safe and cancelled and told == [1])

  // Wrong rules: the named invariant must fail.
  run wrong_repeats_run = start(C("whole", 2)).then(accept(1)).then(piece("go"))
    .then(breakWith("cut", (h, l, b) => temporary(h) and l > 0)).then(accept(1)).then(piece("go"))
    .expect(not(no_more) and not(one_object))

  run wrong_early_run = start(C("whole", 2)).then(acceptWith(1, true))
    .then(breakWith("cut", (h, l, b) => temporary(h) and l > 0)).then(acceptWith(2, true))
    .expect(not(one_object))

  run wrong_short_run = start(C("whole", 0)).then(accept(1)).then(piece("go"))
    .then(endWith("go", (k, n) => ""))
    .expect(not(whole_object))

  run wrong_deaf_run = start(C("whole", 0)).then(accept(1)).then(pieceWith("stop", false))
    .expect(not(stop_is_heeded))

  run wrong_endless_run = start(C("whole", 0)).then(accept(1))
    .then(breakWith("cut", (h, l, b) => true)).then(refuse("dial"))
    .expect(not(bounded))
}
