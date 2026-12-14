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
  var prev: str       // phase before the last step (for absorbing checks)
  var op: str         // last operation (recorded from init onward)
  var arg: int        // last operation input, -1 when none

  pure def terminal(p: str): bool = p == "accepted" or p == "failed"

  action go(o: str, a: int, ph: str, st: List[int], nd: int, rk: int, v: str): bool = all {
    phase' = ph,
    stack' = st,
    nodes' = nd,
    fresh' = false,
    rootKind' = rk,
    verdict' = v,
    prev' = phase,
    op' = o,
    arg' = a,
  }

  action failStep(o: str, a: int): bool =
    go(o, a, "failed", stack, nodes, rootKind, verdict)

  action init = all {
    phase' = "prolog",
    stack' = List(),
    nodes' = 0,
    fresh' = true,
    rootKind' = -1,
    verdict' = "none",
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
    prev' = phase,
    op' = "stutter",
    arg' = -1,
  }

  action evDecl = all {
    not(terminal(phase)),
    if (fresh) go("decl", -1, phase, stack, nodes, rootKind, verdict)
    else failStep("decl", -1),
  }

  action evMisc = all {
    not(terminal(phase)),
    go("misc", -1, phase, stack, nodes, rootKind, verdict),
  }

  action evWs = all {
    not(terminal(phase)),
    go("ws", -1, phase, stack, nodes, rootKind, verdict),
  }

  action evData = all {
    not(terminal(phase)),
    if (phase == "open") go("data", -1, phase, stack, nodes, rootKind, verdict)
    else failStep("data", -1),
  }

  action evOpen(n: int, isEmpty: bool): bool = {
    val name = if (isEmpty) "empty" else "start"
    val rk = if (length(stack) == 0) { if (n == 0) 0 else 1 } else rootKind
    all {
      not(terminal(phase)),
      if (phase == "closed" or length(stack) >= MAX_DEPTH or nodes >= MAX_NODES)
        failStep(name, n)
      else if (isEmpty)
        go(name, n, if (length(stack) == 0) "closed" else phase, stack, nodes + 1, rk, verdict)
      else
        go(name, n, "open", stack.append(n), nodes + 1, rk, verdict),
    }
  }

  // Closing tag with name n: matches only the innermost open element.
  action evClose(n: int): bool = all {
    not(terminal(phase)),
    if (phase == "open" and length(stack) > 0 and stack[length(stack) - 1] == n)
      go("end", n,
         if (length(stack) == 1) "closed" else "open",
         stack.slice(0, length(stack) - 1), nodes, rootKind, verdict)
    else
      failStep("end", n),
  }

  action evInvalid = all {
    not(terminal(phase)),
    failStep("invalid", -1),
  }

  action evEof = all {
    not(terminal(phase)),
    if (phase == "closed")
      go("eof", -1, "accepted", stack, nodes, rootKind,
         if (rootKind == 0) "service_error" else "success")
    else failStep("eof", -1),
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
  val boundedCounts = length(stack) <= MAX_DEPTH and nodes <= MAX_NODES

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
    verdict == "none" implies phase != "accepted",
  }

  // Failure is absorbing.
  val failureAbsorbing = prev == "failed" implies phase == "failed"

  val safe = and {
    boundedCounts,
    phaseShape,
    verdictSound,
    failureAbsorbing,
  }
}
