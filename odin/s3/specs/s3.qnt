// One call of the S3 client: get_object_bytes, download_file or list_all. An exchange is one
// attempt of one request; the trace says what happens to it, the client's rules say what
// follows. The rules are stated here on their own and are compared with the shipped client by
// odin/s3/replay. Signatures are not modelled: the replay checks each one.
module s3 {
  // op: "bytes" | "file" | "list". allowed: the client holds the capability.
  type Cfg = { op: str, retries: int, allowed: bool, signed: bool }
  // how: see HOWS. tok, more: the answer of an accepted page. fault: what fails in the file
  // system afterwards, "" | "unlink" | "rename" | "both".
  // act "cancel": the signal is requested between two exchanges.
  type Last = { act: str, how: str, tok: int, more: bool, fault: str }

  var cfg: Cfg
  var request: str     // "head" | "get" | "page"
  var tries: int       // attempts of this request
  var sends: int       // exchanges of the whole call
  var wait: int        // sleep after this exchange, 0 when none
  var status: int      // of the last attempt, 0 when no answer arrived
  var wrote: str       // what the last exchange put into the stage: "" | "object" | "foreign"
  var stage: str       // "none" | "owned" | "orphaned"
  var cleanup: bool    // the failed removal is reported
  var pages: int
  var used: List[int]  // continuation tokens, in the order of use
  var phase: str       // "running" | "done"
  var err: str
  var got: str         // what the caller has: "" | "object" | "foreign" (for "list": all keys)
  var heard: int       // exchanges that had begun when the signal was requested, NOT_YET before
  var last: Last

  pure val NOT_YET = 0 - 1

  pure val PAGES = 3
  pure val HOWS = Set("clock", "dial", "cut", "busy", "big", "slow", "gone", "changed",
    "moved", "same", "trust", "bad", "stopped", "ok")

  // ---- the environment ----------------------------------------------------------

  pure def statusOf(how: str): int =
    if (how == "cut" or how == "bad" or how == "ok") 200
    else if (how == "busy" or how == "big") 503
    else if (how == "slow") 400
    else if (how == "gone") 404
    else if (how == "changed") 412
    else if (how == "moved") 301
    else if (how == "same") 304
    else 0

  // An answer to HEAD has no body, so it cannot be cut or name an error. A page has no
  // validator, so "bad" exists for an object only.
  pure def possible(r: str, how: str): bool =
    if (r == "head") not(how.in(Set("cut", "slow", "big", "bad")))
    else if (r == "page") how != "bad"
    else true

  // ---- the client's rules -------------------------------------------------------

  // left: repeats still allowed.
  pure def again(how: str, st: int, left: int): bool = and {
    left > 0,
    how == "dial" or how == "cut" or how == "slow" or st == 503,
  }

  pure def waitMs(n: int): int = 50 * 2^n

  // Where the body goes. good: the head carries the expected status and validator.
  pure def sink(st: int, good: bool): str =
    if (st < 200 or st > 299) "memory" else if (good) "file" else "nowhere"

  pure def errorOf(op: str, how: str): str =
    if (how == "clock") "Clock"
    else if (how == "slow") "Http_Error"
    else if (how == "gone") (if (op == "list") "Not_Found_Bucket" else "Not_Found_Object")
    else if (how == "changed") "Precondition_Failed"
    else if (how == "moved") "Redirect_Refused"
    else if (how == "same") "Not_Modified"
    else if (how == "trust") "Tls_Validation"
    else if (how == "stopped") "Invalid_Input"
    else if (how == "bad") (if (op == "file") "Precondition_Failed" else "Invalid_Response")
    else "Unavailable"

  pure def seen(l: List[int], x: int): bool = l.foldl(false, (a, y) => a or x == y)

  pure def pageError(n: int, l: List[int], tok: int, more: bool): str =
    if (not(more)) ""
    else if (tok == 0) "Page_Missing_Token"
    else if (seen(l, tok)) "Page_Cycle"
    else if (n >= PAGES) "Page_Budget"
    else ""

  // ---- actions ------------------------------------------------------------------

  action start(c: Cfg): bool = all {
    cfg' = c,
    request' = if (c.op == "file") "head" else if (c.op == "bytes") "get" else "page",
    tries' = 0, sends' = 0, wait' = 0, status' = 0, wrote' = "", stage' = "none",
    heard' = NOT_YET, cleanup' = false, pages' = 0, used' = [], phase' = "running", err' = "", got' = "",
    last' = { act: "init", how: "", tok: 0, more: false, fault: "" },
  }

  action init = {
    nondet o = Set("bytes", "file", "list").oneOf()
    nondet r = Set(0, 1, 2).oneOf()
    nondet a = Set(true, false).oneOf()
    nondet s = Set(true, false).oneOf()
    start({ op: o, retries: r, allowed: a, signed: s })
  }

  action refuse = all {
    phase == "running", sends == 0, tries == 0, not(cfg.allowed),
    phase' = "done", err' = "Policy_Denied",
    cfg' = cfg, request' = request, tries' = tries, sends' = sends, wait' = wait,
    status' = status, wrote' = wrote, stage' = stage, cleanup' = cleanup, pages' = pages,
    used' = used, got' = got, heard' = heard,
    last' = { act: "refuse", how: "", tok: 0, more: false, fault: "" },
  }

  action exchangeWith(how: str, tok: int, more: bool, fault: str, may: (bool) => bool,
      rep: (str, int, int) => bool, into: (int, bool) => str): bool = {
    val st = statusOf(how)
    val toFile = cfg.op == "file" and request == "get"
    val isPage = request == "page" and how == "ok"
    val wants = rep(how, st, cfg.retries - tries)
    val sent = how != "clock"
    // Bytes reach a file only for a download, and only if the head sends them there.
    val body =
      if (not(toFile) or not(sent) or st == 0 or into(st, how != "bad") != "file") ""
      else if (how == "cut" or how == "ok") "object" else "foreign"
    val undoFails = fault == "unlink" or fault == "both"
    val renameFails = fault == "rename" or fault == "both"
    val pageErr = if (isPage) pageError(pages + 1, used, tok, more) else ""
    val stuck = toFile and undoFails
    val failed = how != "ok" and not(wants and not(stuck))
    val nextPage = isPage and more and pageErr == ""
    val nextGet = request == "head" and how == "ok"
    val success = how == "ok" and not(nextGet) and not(nextPage) and pageErr == "" and
      not(toFile and renameFails)
    val ends = failed or success or pageErr != "" or (toFile and how == "ok")
    val undone = toFile and ends and not(success)
    all {
      phase == "running",
      may(cfg.allowed),
      possible(request, how),
      isPage or (tok == 0 and not(more)),
      more or tok == 0,
      // A fault needs its operation: a rename after "ok", a removal after anything else or
      // after a failed rename.
      fault == "" or toFile,
      how == "ok" implies fault != "unlink",
      how != "ok" implies not(renameFails),
      cfg' = cfg,
      sends' = if (sent) sends + 1 else sends,
      tries' = if (nextGet or nextPage) 0 else tries + 1,
      wait' = if (how != "ok" and wants) waitMs(tries) else 0,
      status' = st,
      wrote' = body,
      request' = if (nextGet) "get" else request,
      stage' =
        if (success) "none"
        else if (undone) (if (undoFails) "orphaned" else "none")
        else if (nextGet or toFile) "owned"
        else stage,
      cleanup' = (undone and undoFails),
      pages' = if (isPage) pages + 1 else pages,
      used' = if (nextPage) used.append(tok) else used,
      phase' = if (ends) "done" else "running",
      err' =
        if (failed) errorOf(cfg.op, how)
        else if (pageErr != "") pageErr
        else if (toFile and how == "ok" and renameFails) "File_Io"
        else "",
      heard' = if (how == "stopped") sends + 1 else heard,
      got' = if (not(success)) "" else if (cfg.op != "file") "object" else body,
      last' = { act: "exchange", how: how, tok: tok, more: more, fault: fault },
    }
  }

  pure def allowedOnly(allowed: bool): bool = allowed

  action exchange(how: str, tok: int, more: bool, fault: str): bool =
    exchangeWith(how, tok, more, fault, allowedOnly, again, sink)

  // The signal is requested during a wait, between two requests of the call, or before the first.
  // Nothing more is sent. A stage that is there is removed. deaf is a wrong client that goes on.
  action cancelWith(fault: str, deaf: bool): bool = {
    val open = stage == "owned"
    val undoFails = fault == "unlink"
    all {
      phase == "running", cfg.allowed, heard == NOT_YET,
      fault == "" or (undoFails and open),
      cfg' = cfg, request' = request, tries' = tries, sends' = sends, wait' = if (deaf) wait else 0,
      status' = if (tries == 0) 0 else status, wrote' = wrote,
      stage' = if (deaf or not(open)) stage else if (undoFails) "orphaned" else "none",
      cleanup' = (not(deaf) and undoFails), pages' = pages, used' = used,
      phase' = if (deaf) "running" else "done", err' = if (deaf) "" else "Invalid_Input", got' = got,
      heard' = sends,
      last' = { act: "cancel", how: "", tok: 0, more: false, fault: fault },
    }
  }
  action cancel(fault: str): bool = cancelWith(fault, false)

  action rest = all {
    phase == "done",
    cfg' = cfg, request' = request, tries' = tries, sends' = sends, wait' = wait,
    status' = status, wrote' = wrote, stage' = stage, cleanup' = cleanup, pages' = pages,
    used' = used, phase' = phase, err' = err, got' = got, heard' = heard,
    last' = { act: "rest", how: "", tok: 0, more: false, fault: "" },
  }

  action step = {
    nondet how = HOWS.oneOf()
    nondet tok = Set(0, 1, 2, 3).oneOf()  // one more than the page budget leaves room for
    nondet more = Set(true, false).oneOf()
    nondet fault = Set("", "unlink", "rename", "both").oneOf()
    if (how == "stopped" and tok == 0 and more) cancel(fault) else any { refuse, exchange(how, tok, more, fault), rest }
  }

  // ---- invariants ---------------------------------------------------------------

  // C1
  val no_right_no_send = not(cfg.allowed) implies sends == 0

  // C2
  val bounded = and {
    tries <= cfg.retries + 1,
    sends <= (if (cfg.op == "bytes") 1 else if (cfg.op == "file") 2 else PAGES) * (cfg.retries + 1),
  }
  val waits = (wait != 0) implies (tries >= 1 and wait == waitMs(tries - 1))

  // C3
  val clean_bytes = wrote != "foreign" and got != "foreign"

  // C4
  val final_is_final =
    (Set(301, 304, 404, 412).contains(status) or last.how == "trust" or last.how == "clock")
      implies (phase == "done" and wait == 0)

  // C5: once the signal is requested nothing more is sent or repeated, and the call has failed.
  val cancel_ends = (heard != NOT_YET) implies and {
    sends == heard, phase == "done", wait == 0, err == "Invalid_Input", got == "",
  }

  // A finished call has its result or an error, never both, and reports a stage left behind.
  val honest_end = and {
    (phase == "done") implies ((err == "") iff (got == "object")),
    (phase == "running") implies got == "",
    (phase == "done") implies stage != "owned",
    cleanup iff stage == "orphaned",
  }

  // A complete listing ends with a page that said so, and no token was used twice.
  val whole_list = and {
    (cfg.op == "list" and got == "object" and last.act == "exchange") implies not(last.more),
    used.indices().forall(i => used.indices().forall(j => i == j or used[i] != used[j])),
    pages <= PAGES,
  }

  val safe = and {
    no_right_no_send, bounded, waits, clean_bytes, final_is_final, cancel_ends, honest_end, whole_list,
  }

  // ---- runs ---------------------------------------------------------------------

  pure def C(o: str, r: int): Cfg = { op: o, retries: r, allowed: true, signed: true }

  action x(how: str): bool = exchange(how, 0, false, "")
  action page(tok: int): bool = exchange("ok", tok, true, "")

  run bytes_retry_run = start(C("bytes", 2)).then(x("big")).then(x("slow")).then(x("ok"))
    .expect(safe and got == "object" and sends == 3)

  run bytes_exhausted_run = start({ ...C("bytes", 1), signed: false }).then(x("cut")).then(x("dial"))
    .expect(safe and err == "Unavailable" and sends == 2)

  run bytes_changed_run = start(C("bytes", 2)).then(x("busy")).then(x("changed"))
    .expect(safe and err == "Precondition_Failed" and sends == 2)

  run bytes_bad_run = start(C("bytes", 2)).then(x("bad"))
    .expect(safe and err == "Invalid_Response" and sends == 1)

  run bytes_slow_run = start(C("bytes", 0)).then(x("slow"))
    .expect(safe and err == "Http_Error")

  run bytes_gone_run = start(C("bytes", 2)).then(x("gone"))
    .expect(safe and err == "Not_Found_Object" and sends == 1)

  run bytes_clock_run = start(C("bytes", 1)).then(x("dial")).then(x("clock"))
    .expect(safe and err == "Clock" and sends == 1)

  run denied_run = start({ ...C("file", 2), allowed: false }).then(refuse).then(rest)
    .expect(safe and err == "Policy_Denied" and sends == 0)

  run file_saved_run = start(C("file", 1)).then(x("busy")).then(x("ok")).then(x("cut")).then(x("ok"))
    .expect(safe and got == "object" and sends == 4)

  run file_same_run = start(C("file", 2)).then(x("same"))
    .expect(safe and err == "Not_Modified" and stage == "none")

  run file_changed_run = start(C("file", 2)).then(x("ok")).then(x("bad"))
    .expect(safe and err == "Precondition_Failed" and wrote == "")

  run file_orphan_run = start(C("file", 2)).then(x("ok")).then(exchange("cut", 0, false, "unlink"))
    .expect(safe and err == "Unavailable" and stage == "orphaned" and wait == 50)

  run file_rename_run = start(C("file", 0)).then(x("ok")).then(exchange("ok", 0, false, "both"))
    .expect(safe and err == "File_Io" and cleanup and got == "")

  run file_unsaved_run = start(C("file", 0)).then(x("ok")).then(exchange("ok", 0, false, "rename"))
    .expect(safe and err == "File_Io" and stage == "none" and got == "")

  run file_moved_run = start(C("file", 2)).then(x("ok")).then(x("moved"))
    .expect(safe and err == "Redirect_Refused" and stage == "none")

  run list_whole_run = start(C("list", 1)).then(page(1)).then(x("busy")).then(page(2)).then(x("ok"))
    .expect(safe and got == "object" and pages == 3 and sends == 4)

  run list_cycle_run = start(C("list", 0)).then(page(1)).then(page(2)).then(page(1))
    .expect(safe and err == "Page_Cycle")

  run list_budget_run = start(C("list", 0)).then(page(1)).then(page(2)).then(page(3))
    .expect(safe and err == "Page_Budget" and pages == 3 and got == "")

  run list_missing_run = start(C("list", 0)).then(page(0))
    .expect(safe and err == "Page_Missing_Token")

  run list_gone_run = start(C("list", 2)).then(page(1)).then(x("gone"))
    .expect(safe and err == "Not_Found_Bucket")

  run list_trust_run = start(C("list", 2)).then(x("trust"))
    .expect(safe and err == "Tls_Validation" and sends == 1)

  run bytes_stopped_run = start(C("bytes", 2)).then(x("busy")).then(x("stopped"))
    .expect(safe and err == "Invalid_Input" and sends == 2 and tries == 2)

  run bytes_cancel_first_run = start(C("bytes", 2)).then(cancel(""))
    .expect(safe and err == "Invalid_Input" and sends == 0)

  run bytes_cancel_wait_run = start(C("bytes", 2)).then(x("busy")).then(cancel("")).then(rest)
    .expect(safe and err == "Invalid_Input" and sends == 1 and status == 503)

  run file_stopped_run = start(C("file", 2)).then(x("ok")).then(x("stopped"))
    .expect(safe and err == "Invalid_Input" and stage == "none" and sends == 2)

  run file_cancel_wait_run = start(C("file", 2)).then(x("ok")).then(x("cut")).then(cancel("unlink"))
    .expect(safe and err == "Invalid_Input" and stage == "orphaned" and cleanup and sends == 2)

  run list_cancel_run = start(C("list", 1)).then(page(1)).then(cancel(""))
    .expect(safe and err == "Invalid_Input" and pages == 1 and sends == 1)

  // Wrong rules: the named invariant must fail.
  run wrong_repeats_stopped_run = start(C("bytes", 2))
    .then(exchangeWith("stopped", 0, false, "", a => a, (h, s, l) => l > 0, sink))
    .expect(not(cancel_ends))

  run wrong_deaf_run = start(C("bytes", 2)).then(x("busy")).then(cancelWith("", true)).then(x("ok"))
    .expect(not(cancel_ends))

  run wrong_repeats_412_run = start(C("bytes", 2))
    .then(exchangeWith("changed", 0, false, "", a => a, (h, s, l) => l > 0, sink))
    .expect(not(final_is_final))

  run wrong_any_head_run = start(C("file", 0)).then(x("ok"))
    .then(exchangeWith("bad", 0, false, "", a => a, again, (s, g) => "file"))
    .expect(not(clean_bytes))

  run wrong_endless_run = start(C("bytes", 0))
    .then(exchangeWith("busy", 0, false, "", a => a, (h, s, l) => true, sink))
    .then(exchangeWith("busy", 0, false, "", a => a, (h, s, l) => true, sink))
    .expect(not(bounded))

  run wrong_unchecked_run = start({ ...C("bytes", 0), allowed: false })
    .then(exchangeWith("ok", 0, false, "", a => true, again, sink))
    .expect(not(no_right_no_send))
}
