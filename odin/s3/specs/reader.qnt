// One pinned reader: opened by a HEAD, then calls that take bytes from the kept tail or from GETs,
// while somebody replaces the object. The reader has one worker here, so the requests of a call come
// in the order of the object; the order of several workers is the subject of parallel.qnt, which runs
// the same scheduler. The rules of the client are stated here on their own and are compared with the
// shipped reader by odin/s3/replay_reader.
module reader {
  // Everything is in units of the runner. A byte is the pair of its version and its place.
  type Want = { at: int, len: int }
  type Byte = (int, int)
  // What a call asks for, and the joined requests that it must make, written down by hand.
  type Ask = { name: str, wants: List[Want], spans: List[Want], tail: bool }
  // act: "init" | "open" | "call" | "answer" | "replace" | "rest"
  type Last = { act: str, kind: str }

  var now: int                    // version that the server holds
  var pinned: int                 // version of the reader, 0 if it is not open
  var kept: Want                  // the tail that the reader keeps, NOTHING if none
  var bytes: List[Byte]           // its bytes
  var had: Want                   // the kept tail when the call began
  var ask: Ask                    // the running call, or the last one
  var got: List[List[Byte]]       // answers for the first spans of the call
  var tries: int                  // requests sent for the next span
  var sent: int                   // GETs of the call
  var out: List[List[Byte]]       // what the caller has after the call, one list for each range
  var err: str                    // error of the last call or of the open
  var phase: str                  // "closed" | "idle" | "running"
  var last: Last

  pure val SIZE = 10
  pure val RETRIES = 1
  pure val VERSIONS = 2
  pure val NOTHING: Want = { at: SIZE, len: 0 }
  // The limits of the runner: gap 1, span 6, extra 1.
  pure val JOINED: Ask = { name: "joined", wants: [{ at: 5, len: 2 }, { at: 0, len: 2 }, { at: 3, len: 1 }, { at: 0, len: 0 }, { at: 5, len: 2 }],
    spans: [{ at: 0, len: 4 }, { at: 5, len: 2 }], tail: false }
  pure val LONG: Ask = { name: "long", wants: [{ at: 1, len: 7 }, { at: 2, len: 2 }, { at: 9, len: 1 }],
    spans: [{ at: 1, len: 7 }, { at: 9, len: 1 }], tail: false }
  pure val EMPTY: Ask = { name: "empty", wants: [{ at: 10, len: 0 }], spans: [], tail: false }
  pure val ONE: Ask = { name: "one", wants: [{ at: 6, len: 3 }], spans: [{ at: 6, len: 3 }], tail: false }
  pure val EARLY: Ask = { name: "early", wants: [{ at: 5, len: 3 }], spans: [{ at: 5, len: 3 }], tail: false }
  pure val TAIL4: Ask = { name: "tail4", wants: [{ at: 6, len: 4 }], spans: [{ at: 6, len: 4 }], tail: true }
  pure val TAIL2: Ask = { name: "tail2", wants: [{ at: 8, len: 2 }], spans: [{ at: 8, len: 2 }], tail: true }
  pure val NONE: Ask = { name: "", wants: [], spans: [], tail: false }
  pure val ASKS = Set(JOINED, LONG, EMPTY, ONE, EARLY, TAIL4, TAIL2)
  // Only one range of its own, or a tail, is looked up in the kept tail.
  pure val SINGLE = Set("empty", "one", "early", "tail4", "tail2")

  pure def content(v: int, w: Want): List[Byte] = range(w.at, w.at + w.len).foldl([], (l, i) => l.append((v, i)))
  pure def cut(l: List[Byte], from: int, len: int): List[Byte] = l.slice(from, from + len)
  pure def holds(s: Want, w: Want): bool = s.at <= w.at and w.at + w.len <= s.at + s.len

  // ---- the client's rules, parameters so that wrong ones can be tried --------------
  type Rules = {
    follow: bool,   // an answer about another version is taken
    partial: bool,  // a failed call gives what it has
    loose: bool,    // the tail also answers a range that begins before it
    absolute: bool, // a range is cut at its place in the object, not in the answer
    drops: bool,    // a failed prefetch loses the kept tail
    endless: bool,  // a request is repeated without a limit
  }
  pure val RIGHT: Rules = { follow: false, partial: false, loose: false, absolute: false, drops: false, endless: false }

  // Each range is cut out of the first span that holds it.
  pure def cuts(a: Ask, l: List[List[Byte]], r: Rules): List[List[Byte]] =
    a.wants.foldl([], (o, w) => o.append(
      if (w.len == 0) []
      else a.spans.indices().fold([], (x, i) =>
        if (i < l.length() and holds(a.spans[i], w))
          cut(l[i], if (r.absolute) min(w.at, l[i].length() - w.len) else w.at - a.spans[i].at, w.len)
        else x)))
  pure def min(a: int, b: int): int = if (a < b) a else b

  // ---- actions ----------------------------------------------------------------------

  action start = all {
    now' = 1, pinned' = 0, kept' = NOTHING, bytes' = [], had' = NOTHING, ask' = NONE, got' = [], tries' = 0, sent' = 0,
    out' = [], err' = "", phase' = "closed", last' = { act: "init", kind: "" },
  }

  action init = start

  // The answer to the HEAD. weak: a weak ETag. unsized: no Content-Length.
  action open(kind: str): bool = all {
    phase == "closed", last.act == "init",
    pinned' = if (kind == "ok") now else 0,
    phase' = if (kind == "ok") "idle" else "closed",
    err' = if (kind == "ok") "" else if (kind == "gone") "Not_Found_Object" else "Invalid_Response",
    last' = { act: "open", kind: kind },
    now' = now, kept' = kept, bytes' = bytes, had' = had, ask' = ask, got' = got, tries' = tries, sent' = sent, out' = out,
  }

  action replace: bool = all {
    phase != "closed", now < VERSIONS,
    now' = now + 1, last' = { act: "replace", kind: "" },
    pinned' = pinned, kept' = kept, bytes' = bytes, had' = had, ask' = ask, got' = got, tries' = tries, sent' = sent, out' = out,
    err' = err, phase' = phase,
  }

  action callWith(a: Ask, r: Rules): bool = {
    val w = a.wants[0]
    val near = holds(kept, w) or (r.loose and kept.len > 0 and w.at + w.len <= SIZE)
    val here = SINGLE.contains(a.name) and w.len > 0 and near
    val over = here or a.spans.length() == 0
    all {
      phase == "idle",
      had' = kept, ask' = a, got' = [], err' = "",
      tries' = if (over) 0 else 1, sent' = if (over) 0 else 1,
      out' = if (here) [cut(bytes, if (w.at > kept.at) w.at - kept.at else 0, w.len)] else if (over) cuts(a, [], r) else [],
      phase' = if (over) "idle" else "running",
      last' = { act: "call", kind: a.name },
      now' = now, pinned' = pinned, kept' = kept, bytes' = bytes,
    }
  }
  action call(a: Ask): bool = callWith(a, RIGHT)

  // serve: 206 if the object is the pinned one, else 412. ignored: 206 of the present object
  // whatever If-Match says. busy: 503. cut: the connection is lost
  // after one unit, or before the head if the object was replaced.
  action answerWith(kind: str, r: Rules): bool = {
    val s = ask.spans[got.length()]
    val temporary = kind == "busy" or kind == "cut"
    val good = not(temporary) and (now == pinned or (r.follow and kind == "ignored"))
    val repeat = temporary and (r.endless or tries <= RETRIES)
    val all_got = if (good) got.append(content(now, s)) else got
    val done = good and all_got.length() == ask.spans.length()
    val ends = done or not(good or repeat)
    val cut_out = cuts(ask, all_got, r)
    all {
      phase == "running",
      got' = all_got,
      tries' = if (ends) tries else if (repeat) tries + 1 else 1,
      sent' = if (ends) sent else sent + 1,
      err' = if (done or not(ends)) "" else if (temporary) "Unavailable" else "Precondition_Failed",
      out' = if (done or (ends and r.partial)) cut_out else [],
      kept' = if (done and ask.tail) s else if (ends and ask.tail and r.drops) NOTHING else kept,
      bytes' = if (done and ask.tail) content(now, s) else if (ends and ask.tail and r.drops) [] else bytes,
      phase' = if (ends) "idle" else "running",
      last' = { act: "answer", kind: kind },
      now' = now, pinned' = pinned, had' = had, ask' = ask,
    }
  }
  action answer(kind: str): bool = answerWith(kind, RIGHT)

  action rest: bool = all {
    phase == "closed", last.act != "init",
    now' = now, pinned' = pinned, kept' = kept, bytes' = bytes, had' = had, ask' = ask, got' = got, tries' = tries, sent' = sent,
    out' = out, err' = err, phase' = phase, last' = { act: "rest", kind: "" },
  }

  action step = {
    nondet how = Set("ok", "weak", "unsized", "gone").oneOf()
    nondet a = ASKS.oneOf()
    nondet kind = Set("serve", "ignored", "busy", "cut").oneOf()
    any { open(how), call(a), answer(kind), replace, rest }
  }

  // ---- properties -------------------------------------------------------------------

  val ended = phase == "idle" and ask.name != ""
  // G4: a call gives every range whole, at its place, from the pinned version, or nothing at all.
  val exact = ended implies
    (if (err == "") out == ask.wants.foldl([], (o, w) => o.append(content(pinned, w))) else out == [])
  // The tail is the end of the pinned version, and a call that failed did not touch it.
  val tail_right = and {
    kept.at + kept.len == SIZE, bytes == content(pinned, kept),
    (ended and err == "" and ask.tail) implies holds(kept, ask.wants[0]),
    if (ended and err == "" and ask.tail) kept.len >= had.len else kept == had,
  }
  // A failure is told, and no request is sent more often than the client may.
  val bounded = and {
    tries <= RETRIES + 1,
    sent <= ask.spans.length() * (RETRIES + 1),
    phase == "closed" implies pinned == 0,
  }
  val safe = and { exact, tail_right, bounded }

  // ---- runs -------------------------------------------------------------------------

  run opened = start.then(open("ok"))
  run joined_run = opened.then(call(JOINED)).then(answer("serve")).then(answer("serve"))
    .expect(safe and out[0] == [(1, 5), (1, 6)] and out[2] == [(1, 3)] and out[3] == [] and sent == 2)
  run long_run = opened.then(call(LONG)).then(answer("cut")).then(answer("serve")).then(answer("busy")).then(answer("serve"))
    .expect(safe and err == "" and sent == 4)
  run empty_run = opened.then(call(EMPTY)).expect(safe and out == [[]] and sent == 0)
  run spent_run = opened.then(call(JOINED)).then(answer("serve")).then(answer("busy")).then(answer("cut"))
    .expect(safe and err == "Unavailable" and out == [])
  run changed_run = opened.then(call(JOINED)).then(answer("serve")).then(replace).then(answer("serve"))
    .expect(safe and err == "Precondition_Failed" and out == [])
  run ignored_run = opened.then(replace).then(call(ONE)).then(answer("ignored")).expect(safe and err == "Precondition_Failed")
  run lost_run = opened.then(call(ONE)).then(replace).then(answer("cut")).expect(phase == "running" and sent == 2)
    .then(answer("serve")).expect(safe and err == "Precondition_Failed")
  run tail_run = opened.then(call(TAIL4)).then(answer("serve")).then(replace).then(call(ONE))
    .expect(safe and out == [[(1, 6), (1, 7), (1, 8)]] and sent == 0)
  run tail_again_run = opened.then(call(TAIL4)).then(answer("serve")).then(call(TAIL2))
    .expect(safe and out == [[(1, 8), (1, 9)]] and sent == 0 and kept.len == 4)
  run tail_more_run = opened.then(call(TAIL2)).then(answer("serve")).then(call(TAIL4)).then(answer("serve"))
    .expect(safe and kept.len == 4)
  run tail_failed_run = opened.then(call(TAIL2)).then(answer("serve")).then(replace).then(call(TAIL4)).then(answer("serve"))
    .expect(safe and err == "Precondition_Failed" and kept.len == 2).then(call(TAIL2)).expect(safe and sent == 0)
  run tail_early_run = opened.then(call(TAIL4)).then(answer("serve")).then(call(EARLY)).then(answer("serve"))
    .expect(safe and out == [[(1, 5), (1, 6), (1, 7)]])
  run tail_batch_run = opened.then(call(TAIL4)).then(answer("serve")).then(call(LONG)).then(answer("serve")).then(answer("serve"))
    .expect(safe and sent == 2)
  run weak_run = start.then(open("weak")).then(rest).expect(safe and err == "Invalid_Response")
  run unsized_run = start.then(open("unsized")).then(rest).expect(safe and err == "Invalid_Response")
  run gone_run = start.then(open("gone")).then(rest).expect(safe and err == "Not_Found_Object")

  // Wrong rules: the named invariant must fail.
  run wrong_follow_run = opened.then(call(JOINED)).then(answer("serve")).then(replace)
    .then(answerWith("ignored", { ...RIGHT, follow: true })).expect(not(exact))
  run wrong_partial_run = opened.then(call(JOINED)).then(answer("serve")).then(replace)
    .then(answerWith("serve", { ...RIGHT, partial: true })).expect(not(exact))
  run wrong_loose_run = opened.then(call(TAIL4)).then(answer("serve"))
    .then(callWith(EARLY, { ...RIGHT, loose: true })).expect(not(exact))
  run wrong_absolute_run = opened.then(call(LONG)).then(answer("serve"))
    .then(answerWith("serve", { ...RIGHT, absolute: true })).expect(not(exact))
  run wrong_drops_run = opened.then(call(TAIL2)).then(answer("serve")).then(replace).then(call(TAIL4))
    .then(answerWith("serve", { ...RIGHT, drops: true })).expect(not(tail_right))
  run wrong_endless_run = opened.then(call(ONE)).then(answer("busy"))
    .then(answerWith("busy", { ...RIGHT, endless: true })).expect(not(bounded))
}
