// Document-phase model of odin/s3xml/machine.odin.
//
// Scope: phases, bounded name stack, node count, declaration eligibility and
// root kind. NOT modelled: lexical correctness, UTF-8, entity decoding,
// namespaces, typed shapes, memory safety.
//
// Small bounds so random runs reach both sides of every limit. Odin uses
// 64 / 65536; the machine tests run the same bounds (2 / 3) exhaustively.
module parser {
  pure val MAX_DEPTH: int = 2
  pure val MAX_NODES: int = 3
  // 0 = the S3 Error element, 1 = any other element name
  pure val NAMES: Set[int] = Set(0, 1)

  var phase: str      // "prolog" | "open" | "closed" | "accepted" | "failed"
  var stack: List[int]
  var nodes: int
  var fresh: bool     // no event consumed yet: declaration still eligible
  var rootKind: int   // -1 none, 0 Error, 1 other
  var verdict: str    // "none" | "success" | "service_error"
  var cause: str      // why it failed: "none" | "form" | "limit"
  var prev: str       // phase before the last step (for absorbing checks)
  var op: str         // last operation (recorded from init onward)
  var arg: int        // last operation input, -1 when none

  pure def terminal(p: str): bool = p == "accepted" or p == "failed"

  action go(o: str, a: int, ph: str, st: List[int], nd: int, rk: int, v: str, c: str): bool = all {
    phase' = ph,
    stack' = st,
    nodes' = nd,
    fresh' = false,
    rootKind' = rk,
    verdict' = v,
    cause' = c,
    prev' = phase,
    op' = o,
    arg' = a,
  }

  action failStep(o: str, a: int, c: str): bool =
    go(o, a, "failed", stack, nodes, rootKind, verdict, c)

  action init = all {
    phase' = "prolog",
    stack' = List(),
    nodes' = 0,
    fresh' = true,
    rootKind' = -1,
    verdict' = "none",
    cause' = "none",
    prev' = "none",
    op' = "init",
    arg' = -1,
  }

  action stutter = all {
    terminal(phase),
    phase' = phase,
    stack' = stack,
    nodes' = nodes,
    fresh' = fresh,
    rootKind' = rootKind,
    verdict' = verdict,
    cause' = cause,
    prev' = phase,
    op' = "stutter",
    arg' = -1,
  }

  action evDecl = all {
    not(terminal(phase)),
    if (fresh) go("decl", -1, phase, stack, nodes, rootKind, verdict, "none")
    else failStep("decl", -1, "form"),
  }

  action evMisc = all {
    not(terminal(phase)),
    go("misc", -1, phase, stack, nodes, rootKind, verdict, "none"),
  }

  action evWs = all {
    not(terminal(phase)),
    go("ws", -1, phase, stack, nodes, rootKind, verdict, "none"),
  }

  action evData = all {
    not(terminal(phase)),
    if (phase == "open") go("data", -1, phase, stack, nodes, rootKind, verdict, "none")
    else failStep("data", -1, "form"),
  }

  action evOpen(n: int, isEmpty: bool): bool = {
    val name = if (isEmpty) "empty" else "start"
    val rk = if (length(stack) == 0) { if (n == 0) 0 else 1 } else rootKind
    all {
      not(terminal(phase)),
      if (phase == "closed") failStep(name, n, "form")
      else if (length(stack) >= MAX_DEPTH or nodes >= MAX_NODES) failStep(name, n, "limit")
      else if (isEmpty)
        go(name, n, if (length(stack) == 0) "closed" else phase, stack, nodes + 1, rk, verdict, "none")
      else
        go(name, n, "open", stack.append(n), nodes + 1, rk, verdict, "none"),
    }
  }

  // Closing tag with name n: matches only the innermost open element.
  action evClose(n: int): bool = all {
    not(terminal(phase)),
    if (phase == "open" and length(stack) > 0 and stack[length(stack) - 1] == n)
      go("end", n,
         if (length(stack) == 1) "closed" else "open",
         stack.slice(0, length(stack) - 1), nodes, rootKind, verdict, "none")
    else
      failStep("end", n, "form"),
  }

  action evInvalid = all {
    not(terminal(phase)),
    failStep("invalid", -1, "form"),
  }

  action evEof = all {
    not(terminal(phase)),
    if (phase == "closed")
      go("eof", -1, "accepted", stack, nodes, rootKind,
         if (rootKind == 0) "service_error" else "success", "none")
    else failStep("eof", -1, "form"),
  }

  action step = any {
    evDecl,
    evMisc,
    evWs,
    evData,
    { nondet n = NAMES.oneOf()
      evOpen(n, false) },
    { nondet n = NAMES.oneOf()
      evOpen(n, true) },
    { nondet n = NAMES.oneOf()
      evClose(n) },
    evInvalid,
    evEof,
    stutter,
  }

  // Invariants -------------------------------------------------------------
  // Each line is broken by at least one wrong run below.
  val boundedCounts = and {
    length(stack) <= MAX_DEPTH,
    nodes <= MAX_NODES,
  }

  val phaseShape = and {
    phase == "prolog" implies (length(stack) == 0 and nodes == 0 and rootKind == -1),
    phase == "open" implies (length(stack) > 0 and rootKind >= 0),
    (phase == "closed" or phase == "accepted") implies (length(stack) == 0 and rootKind >= 0 and nodes >= 1),
  }

  // Acceptance needs one complete root; Error roots never yield success.
  val verdictSound = and {
    verdict == "success" implies (phase == "accepted" and rootKind == 1),
    verdict == "service_error" implies (phase == "accepted" and rootKind == 0),
    phase == "accepted" implies verdict != "none",
  }

  // A failure has a cause, and "limit" is said only at a limit.
  val causeSound = and {
    (cause == "none") == (phase != "failed"),
    cause == "limit" implies (length(stack) == MAX_DEPTH or nodes == MAX_NODES),
  }

  // Both ends are absorbing.
  val absorbing = and {
    prev == "failed" implies phase == "failed",
    prev == "accepted" implies phase == "accepted",
  }

  val safe = and {
    boundedCounts,
    phaseShape,
    verdictSound,
    causeSound,
    absorbing,
  }

  // Right runs -------------------------------------------------------------
  run nested_run = init.then(evOpen(1, false)).then(evWs).then(evOpen(0, true)).then(evClose(1)).then(evEof).then(stutter)
    .expect(safe and verdict == "success" and nodes == 2)
  run declared_run = init.then(evDecl).then(evMisc).then(evOpen(0, true)).then(evWs).then(evMisc).then(evEof)
    .expect(safe and verdict == "service_error")
  run error_child_run = init.then(evOpen(1, false)).then(evOpen(0, false)).then(evData).then(evClose(0)).then(evClose(1)).then(evEof)
    .expect(safe and verdict == "success")
  run depth_run = init.then(evOpen(0, false)).then(evOpen(1, false)).then(evOpen(1, false)).then(stutter)
    .expect(safe and cause == "limit" and nodes == 2)
  run depth_empty_run = init.then(evOpen(1, false)).then(evOpen(1, false)).then(evOpen(0, true))
    .expect(safe and cause == "limit" and nodes == 2)
  run nodes_run = init.then(evOpen(1, false)).then(evOpen(1, true)).then(evOpen(1, true)).then(evOpen(1, true))
    .expect(safe and cause == "limit" and nodes == 3)
  run nodes_edge_run = init.then(evOpen(1, false)).then(evOpen(1, true)).then(evOpen(0, true)).then(evClose(1)).then(evEof)
    .expect(safe and verdict == "success" and nodes == 3)
  run mismatch_run = init.then(evOpen(0, false)).then(evOpen(1, false)).then(evClose(0)).then(stutter)
    .expect(safe and cause == "form")
  // Complete but for the name: only the comparison of the names refuses it.
  run crossed_run = init.then(evOpen(0, false)).then(evClose(1)).expect(safe and cause == "form")
  run late_decl_run = init.then(evWs).then(evDecl).expect(safe and cause == "form")
  run text_before_run = init.then(evData).expect(safe and cause == "form")
  run text_after_run = init.then(evOpen(1, true)).then(evData).expect(safe and cause == "form")
  run second_root_run = init.then(evOpen(1, true)).then(evOpen(0, true)).expect(safe and cause == "form")
  run stray_end_run = init.then(evClose(1)).expect(safe and cause == "form")
  run unclosed_run = init.then(evOpen(1, false)).then(evEof).expect(safe and cause == "form")
  run nothing_run = init.then(evEof).expect(safe and cause == "form")
  run invalid_run = init.then(evOpen(1, false)).then(evInvalid).expect(safe and cause == "form")

  // Wrong rules: each breaks the named invariant ---------------------------
  run wrong_deep_run = init.then(evOpen(1, false)).then(evOpen(1, false))
    .then(go("start", 1, "open", stack.append(1), 3, 1, "none", "none")).expect(not(boundedCounts))
  run wrong_many_run = init.then(evOpen(1, false)).then(evOpen(1, true)).then(evOpen(1, true))
    .then(go("empty", 1, "open", stack, 4, 1, "none", "none")).expect(not(boundedCounts))
  run wrong_prolog_run = init.then(go("empty", 1, "prolog", stack, 1, 1, "none", "none")).expect(not(phaseShape))
  run wrong_unclosed_run = init.then(evOpen(1, false))
    .then(go("end", 1, "open", List(), 1, 1, "none", "none")).expect(not(phaseShape))
  run wrong_truncated_run = init.then(evOpen(1, false))
    .then(go("eof", -1, "accepted", stack, 1, 1, "success", "none")).expect(not(phaseShape))
  run wrong_error_passes_run = init.then(evOpen(0, true))
    .then(go("eof", -1, "accepted", stack, 1, 0, "success", "none")).expect(not(verdictSound))
  run wrong_blamed_run = init.then(evOpen(1, true))
    .then(go("eof", -1, "accepted", stack, 1, 1, "service_error", "none")).expect(not(verdictSound))
  run wrong_silent_run = init.then(evOpen(1, true))
    .then(go("eof", -1, "accepted", stack, 1, 1, "none", "none")).expect(not(verdictSound))
  run wrong_no_cause_run = init.then(evOpen(1, false))
    .then(failStep("invalid", -1, "none")).expect(not(causeSound))
  run wrong_limit_run = init.then(evOpen(1, false)).then(failStep("end", 0, "limit")).expect(not(causeSound))
  run wrong_revives_run = init.then(evInvalid)
    .then(go("misc", -1, "prolog", stack, 0, -1, "none", "none")).expect(not(absorbing))
  run wrong_reopens_run = init.then(evOpen(1, true)).then(evEof)
    .then(go("misc", -1, "closed", stack, 1, 1, "none", "none")).expect(not(absorbing))
}
