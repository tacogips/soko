// Exchange lifecycle model for the synchronous S3 HTTP/1.1 transport.
// Mirrors odin/http/model.odin (m_step / m_safe). Covers validation, dial,
// trust or authorized plaintext, send, interim/final head, sink decision,
// fixed body progress, EOF, timeout and terminal cleanup. It does not model
// real TLS, OS timing or file behaviour.
module http {
  type Phase =
    | Init | Validated | Dialed | Trusted | Sent | Head | Body | Done | Failed

  type State = {
    phase: Phase,
    attempts: int,
    authorized: bool,
    tls: bool,
    sent: bool,
    bodyless: bool,
    accepted: bool,
    delivered: bool,
    interim: int,
    remaining: int,
    committed: int,
    cleanups: int
  }

  pure val CAP = 2
  pure val MAX_INTERIM = 2

  var s: State
  // Operation and decoded inputs, recorded for replay against the Odin model.
  var op: str
  var arg: int
  var flag: bool

  pure val INIT: State = {
    phase: Init, attempts: 0, authorized: false, tls: false, sent: false,
    bodyless: false, accepted: false, delivered: false, interim: 0,
    remaining: 0, committed: 0, cleanups: 0
  }

  pure def failState(x: State): State = { ...x, phase: Failed, cleanups: x.cleanups + 1 }

  action init = all {
    s' = INIT,
    op' = "init",
    arg' = 0,
    flag' = false,
  }

  action validateOk = all {
    s.phase == Init,
    s' = { ...s, phase: Validated },
    op' = "Validate_Ok", arg' = 0, flag' = false,
  }

  action validateBad = all {
    s.phase == Init,
    s' = failState(s),
    op' = "Validate_Bad", arg' = 0, flag' = false,
  }

  action dialTls = all {
    s.phase == Validated,
    s' = { ...s, phase: Dialed, attempts: s.attempts + 1, tls: true },
    op' = "Dial_Tls", arg' = 0, flag' = false,
  }

  // Plaintext only after opt-in and a literal loopback target.
  action dialPlainLoopback = all {
    s.phase == Validated,
    s' = { ...s, phase: Trusted, attempts: s.attempts + 1, authorized: true },
    op' = "Dial_Plain_Loopback", arg' = 0, flag' = false,
  }

  action dialPlainDenied = all {
    s.phase == Validated,
    s' = failState(s),
    op' = "Dial_Plain_Denied", arg' = 0, flag' = false,
  }

  action dialFail = all {
    s.phase == Validated,
    s' = { ...failState(s), attempts: s.attempts + 1 },
    op' = "Dial_Fail", arg' = 0, flag' = false,
  }

  action trustOk = all {
    s.phase == Dialed,
    s.tls,
    s' = { ...s, phase: Trusted, authorized: true },
    op' = "Trust_Ok", arg' = 0, flag' = false,
  }

  action trustBad = all {
    s.phase == Dialed,
    s' = failState(s),
    op' = "Trust_Bad", arg' = 0, flag' = false,
  }

  action sendDone = all {
    s.phase == Trusted,
    s.authorized,
    s' = { ...s, phase: Sent, sent: true },
    op' = "Send_Done", arg' = 0, flag' = false,
  }

  action interimHead = all {
    s.phase == Sent,
    s.interim < MAX_INTERIM,
    s' = { ...s, interim: s.interim + 1 },
    op' = "Interim", arg' = 0, flag' = false,
  }

  action finalHead(n: int, bl: bool): bool = all {
    s.phase == Sent,
    n >= 0,
    n <= CAP + 1,
    s' = { ...s, phase: Head, bodyless: bl, remaining: if (bl) 0 else n },
    op' = "Final_Head", arg' = n, flag' = bl,
  }

  action reject = all {
    s.phase == Head,
    s' = failState(s),
    op' = "Reject", arg' = 0, flag' = false,
  }

  action accept = all {
    s.phase == Head,
    s' =
      if (s.remaining > CAP) failState(s)
      else if (s.remaining == 0) { ...s, phase: Done, accepted: true, cleanups: s.cleanups + 1 }
      else { ...s, phase: Body, accepted: true },
    op' = "Accept", arg' = 0, flag' = false,
  }

  action bodyBytes(k: int): bool = all {
    s.phase == Body,
    k >= 1,
    k <= s.remaining,
    k <= CAP - s.committed,
    s' =
      if (s.remaining - k == 0)
        { ...s, phase: Done, committed: s.committed + k, remaining: 0,
          delivered: true, cleanups: s.cleanups + 1 }
      else
        { ...s, committed: s.committed + k, remaining: s.remaining - k, delivered: true },
    op' = "Body_Bytes", arg' = k, flag' = false,
  }

  action eof = all {
    s.phase != Init,
    s.phase != Done,
    s.phase != Failed,
    s' = failState(s),
    op' = "Eof", arg' = 0, flag' = false,
  }

  action timeout = all {
    s.phase != Init,
    s.phase != Done,
    s.phase != Failed,
    s' = failState(s),
    op' = "Timeout", arg' = 0, flag' = false,
  }

  action step = any {
    validateOk, validateBad, dialTls, dialPlainLoopback, dialPlainDenied, dialFail,
    trustOk, trustBad, sendDone, interimHead, reject, accept, eof, timeout,
    nondet n = 0.to(CAP + 1).oneOf()
    nondet bl = Set(true, false).oneOf()
    finalHead(n, bl),
    nondet k = 1.to(CAP).oneOf()
    bodyBytes(k),
  }

  def terminal(x: State): bool = x.phase == Done or x.phase == Failed

  val safe = and {
    not(s.sent and not(s.authorized)),   // no unauthorized send
    s.attempts <= 1,                     // at most one attempt
    not(s.delivered and not(s.accepted)),// no delivery before acceptance
    not(s.bodyless and s.delivered),     // none on HEAD/204/304
    s.committed >= 0 and s.committed <= CAP,
    s.remaining >= 0,
    (s.phase == Done) implies (s.remaining == 0 and s.accepted and s.sent),
    if (terminal(s)) s.cleanups == 1 else s.cleanups == 0,
  }
}
