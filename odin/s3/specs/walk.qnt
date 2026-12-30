// One call of list_all: the page walk with its page, entry, byte and token budgets. The server
// may answer anything. The client's rules are stated here on their own and are compared by
// odin/s3/replay_walk with the shipped `Walk` and with `list_all`. Repeats of a failed
// request are the subject of s3.qnt; here a request that fails has failed for good.
module walk {
  // Limits of the client. bytes and response are in units of the runner.
  type Cfg = { pages: int, entries: int, bytes: int, tokens: int, response: int }
  // An answer: size of the body, decoded text in it, objects, common prefixes, the token
  // (0: none) and whether the page is truncated.
  type Page = { size: int, text: int, objects: int, prefixes: int, tok: int, more: bool }
  // act: "init" | "page" | "fail" | "rest". why: "" | "gone" | "garbage".
  type Last = { act: str, page: Page, why: str }

  var cfg: Cfg
  var pages: int
  var entries: int
  var bytes: int
  var tokens: int
  var used: List[int]   // tokens sent, in order
  var given: List[int]  // what the server listed: k > 0 is object k, k < 0 is prefix -k
  var out: List[int]    // what the caller got
  var room: int         // the largest answer the next request may read, 0 at the end
  var phase: str        // "running" | "done"
  var err: str
  var last: Last

  pure val NO_PAGE: Page = { size: 0, text: 0, objects: 0, prefixes: 0, tok: 0, more: false }
  pure val CFGS = Set(
    { pages: 3, entries: 3, bytes: 6, tokens: 3, response: 4 },
    { pages: 3, entries: 4, bytes: 4, tokens: 5, response: 3 },
    { pages: 2, entries: 2, bytes: 9, tokens: 2, response: 4 },
    { pages: 4, entries: 4, bytes: 9, tokens: 5, response: 3 },
    { pages: 1, entries: 1, bytes: 3, tokens: 1, response: 3 })
  // Every answer has markup, so its text is smaller than its size.
  pure val ANSWERS = Set((2, 1), (3, 1), (3, 2), (4, 2))
  pure val LISTED = Set((0, 0), (1, 0), (2, 0), (0, 1), (1, 1))
  pure val TOKENS = Set(0, 1, 2, 3)

  // Token 1 is one byte long, the others two.
  pure def len(tok: int): int = if (tok == 0) 0 else if (tok == 1) 1 else 2
  pure def min(a: int, b: int): int = if (a < b) a else b
  pure def has(l: List[int], x: int): bool = l.foldl(false, (a, y) => a or x == y)

  // ---- the client's rules -------------------------------------------------------

  type Walk = { pages: int, entries: int, bytes: int, tokens: int, used: List[int] }

  pure def judge(c: Cfg, w: Walk, p: Page): str = {
    if (w.pages + 1 > c.pages or w.entries + p.objects + p.prefixes > c.entries or
        w.bytes + p.text > c.bytes) "Page_Budget"
    else if (not(p.more)) "Done"
    else if (p.tok == 0) "Page_Missing_Token"
    else if (has(w.used, p.tok)) "Page_Cycle"
    else if (w.pages + 2 > c.pages or w.tokens + len(p.tok) > c.tokens) "Page_Budget"
    else "Next"
  }

  pure def roomFor(c: Cfg, used_bytes: int): int = min(c.response, c.bytes - used_bytes)

  // ---- actions ------------------------------------------------------------------

  action start(c: Cfg): bool = all {
    cfg' = c, pages' = 0, entries' = 0, bytes' = 0, tokens' = 0, used' = [], given' = [],
    out' = [], room' = roomFor(c, 0), phase' = "running", err' = "",
    last' = { act: "init", page: NO_PAGE, why: "" },
  }

  action init = {
    nondet c = CFGS.oneOf()
    start(c)
  }

  // kept: what the caller has after an error, [] in the shipped client.
  action answerWith(p: Page, rule: (Cfg, Walk, Page) => str,
      kept: (List[int]) => List[int]): bool = {
    val w = { pages: pages, entries: entries, bytes: bytes, tokens: tokens, used: used }
    val read = p.size <= room
    val v = rule(cfg, w, p)
    // A page is charged before its token is judged.
    val counted = read and (v != "Page_Budget" or judge(cfg, w, { ...p, more: false }) == "Done")
    val bytes2 = if (counted) bytes + p.text else bytes
    val onward = read and v == "Next"
    val seen = if (read) given
        .concat(range(0, p.objects).foldl([], (l, i) => l.append(count(given, true) + i + 1)))
        .concat(range(0, p.prefixes).foldl([], (l, i) => l.append(0 - (count(given, false) + i + 1))))
      else given
    all {
      phase == "running",
      p.more or p.tok < 2,  // one stray token on a last page is enough
      cfg' = cfg,
      pages' = if (counted) pages + 1 else pages,
      entries' = if (counted) entries + p.objects + p.prefixes else entries,
      bytes' = bytes2,
      tokens' = if (onward) tokens + len(p.tok) else tokens,
      used' = if (onward) used.append(p.tok) else used,
      given' = seen,
      out' = if (onward) [] else if (read and v == "Done") seen else kept(seen),
      room' = if (onward) roomFor(cfg, bytes2) else 0,
      phase' = if (onward) "running" else "done",
      err' = if (not(read)) "Limit" else if (onward or v == "Done") "" else v,
      last' = { act: "page", page: p, why: "" },
    }
  }

  // The objects (or prefixes) listed so far.
  pure def count(l: List[int], objects: bool): int =
    l.foldl(0, (n, x) => if ((x > 0) == objects) n + 1 else n)

  // Veil translates a named function passed to an action.
  pure def nothingKept(l: List[int]): List[int] = []

  action answer(p: Page): bool = answerWith(p, judge, nothingKept)

  action failed(why: str): bool = all {
    phase == "running",
    cfg' = cfg, pages' = pages, entries' = entries, bytes' = bytes, tokens' = tokens,
    used' = used, given' = given, out' = [], room' = 0, phase' = "done",
    err' = if (why == "gone") "Not_Found_Bucket" else "Invalid_Response",
    last' = { act: "fail", page: NO_PAGE, why: why },
  }

  action rest = all {
    phase == "done",
    cfg' = cfg, pages' = pages, entries' = entries, bytes' = bytes, tokens' = tokens,
    used' = used, given' = given, out' = out, room' = room, phase' = phase, err' = err,
    last' = { act: "rest", page: NO_PAGE, why: "" },
  }

  action answers = {
    nondet a = ANSWERS.oneOf()
    nondet n = LISTED.oneOf()
    nondet tok = TOKENS.oneOf()
    nondet more = Set(true, false).oneOf()
    answer({ size: a._1, text: a._2, objects: n._1, prefixes: n._2, tok: tok, more: more })
  }

  action failures = {
    nondet why = Set("gone", "garbage").oneOf()
    failed(why)
  }

  action step = any { answers, failures, rest }

  // ---- invariants ---------------------------------------------------------------

  // W1: success means that the last answer was not truncated and nothing listed is missing.
  val complete = (phase == "done" and err == "" and last.act == "page") implies
    (not(last.page.more) and out == given)

  // W2
  val no_token_twice = used.indices().forall(i => used.indices().forall(j => i == j or used[i] != used[j]))

  // W3. Text is smaller than its answer, so an answer that fits in `room` cannot spend the
  // whole byte budget, and there is room for the next one.
  val within = and {
    pages <= cfg.pages, entries <= cfg.entries, bytes <= cfg.bytes, tokens <= cfg.tokens,
    used.foldl(0, (n, x) => n + len(x)) <= cfg.tokens,
    (phase == "running") iff room > 0, room <= cfg.response, bytes + room <= cfg.bytes,
    length(used) < cfg.pages,
  }

  // W4
  val nothing_partial = (err != "" or phase == "running") implies out == []

  val safe = and { complete, no_token_twice, within, nothing_partial }

  // ---- runs ---------------------------------------------------------------------

  pure val WIDE: Cfg = { pages: 4, entries: 4, bytes: 9, tokens: 5, response: 3 }
  pure val TIGHT: Cfg = { pages: 3, entries: 3, bytes: 6, tokens: 3, response: 4 }
  pure def P(objects: int, prefixes: int, tok: int): Page =
    { size: 2, text: 1, objects: objects, prefixes: prefixes, tok: tok, more: tok != 0 }

  run whole_run = start(WIDE).then(answer(P(2, 0, 1))).then(answer(P(0, 0, 2)))
    .then(answer(P(1, 1, 0))).expect(safe and err == "" and out == [1, 2, 3, -1])
  run stray_run = start(TIGHT).then(answer({ ...P(1, 1, 1), more: false })).then(rest)
    .expect(safe and err == "" and out == [1, -1])
  run cycle_run = start(WIDE).then(answer(P(1, 0, 1))).then(answer(P(1, 0, 2)))
    .then(answer(P(1, 0, 1))).expect(safe and err == "Page_Cycle" and pages == 3)
  run missing_run = start(TIGHT).then(answer(P(1, 0, 1))).then(answer({ ...P(1, 0, 0), more: true }))
    .expect(safe and err == "Page_Missing_Token")
  run pages_run = start({ ...TIGHT, pages: 2, tokens: 9 }).then(answer(P(1, 0, 1)))
    .then(answer(P(0, 0, 2))).expect(safe and err == "Page_Budget" and pages == 2)
  run entries_run = start(TIGHT).then(answer(P(2, 0, 1))).then(answer(P(1, 1, 0)))
    .expect(safe and err == "Page_Budget" and entries == 2)
  run entries_edge_run = start(TIGHT).then(answer(P(2, 0, 1))).then(answer(P(0, 1, 0)))
    .expect(safe and err == "" and entries == 3)
  run tokens_run = start({ ...WIDE, tokens: 3 }).then(answer(P(0, 0, 1))).then(answer(P(0, 0, 2)))
    .then(answer(P(0, 0, 3))).expect(safe and err == "Page_Budget" and tokens == 3)
  run size_run = start(WIDE).then(answer(P(1, 0, 1))).then(answer({ ...P(1, 0, 0), size: 4 }))
    .expect(safe and err == "Limit")
  // The byte budget narrows the room of the third answer to what is left.
  run room_run = start(TIGHT).then(answer({ ...P(1, 0, 1), size: 4, text: 2 }))
    .then(answer({ ...P(1, 0, 2), size: 4, text: 2 })).then(answer({ ...P(1, 0, 0), size: 3 }))
    .expect(safe and err == "Limit" and bytes == 4)
  run room_edge_run = start(TIGHT).then(answer({ ...P(1, 0, 1), size: 4, text: 2 }))
    .then(answer({ ...P(1, 0, 2), size: 4, text: 2 })).then(answer(P(1, 0, 0)))
    .expect(safe and err == "" and out == [1, 2, 3])
  run spent_run = start({ ...TIGHT, bytes: 2 }).then(answer(P(1, 0, 1)))
    .then(answer(P(1, 0, 0))).expect(safe and err == "Limit")
  run gone_run = start(WIDE).then(answer(P(2, 0, 1))).then(failed("gone"))
    .expect(safe and err == "Not_Found_Bucket")
  run garbage_run = start(WIDE).then(answer(P(1, 1, 3))).then(failed("garbage"))
    .expect(safe and err == "Invalid_Response")

  // Wrong rules: the named invariant must fail.
  run wrong_missing_is_done_run = start(WIDE)
    .then(answerWith({ ...P(1, 0, 0), more: true },
      (c, w, p) => { val v = judge(c, w, p) if (v == "Page_Missing_Token") "Done" else v }, l => []))
    .expect(not(complete))
  run wrong_forgets_run = start(WIDE).then(answer(P(1, 0, 1))).then(answer(P(1, 0, 2)))
    .then(answerWith(P(1, 0, 1), (c, w, p) => judge(c, { ...w, used: [w.used[1]] }, p), l => []))
    .expect(not(no_token_twice))
  run wrong_late_check_run = start(TIGHT).then(answer(P(2, 0, 1)))
    .then(answerWith(P(2, 0, 0), (c, w, p) => if (w.entries <= c.entries) "Done" else "Page_Budget", l => []))
    .expect(not(within))
  run wrong_partial_run = start(WIDE).then(answer(P(1, 0, 1)))
    .then(answerWith(P(1, 0, 1), judge, l => l)).expect(not(nothing_partial))
}
