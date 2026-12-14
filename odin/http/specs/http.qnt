// Exchange lifecycle model for the synchronous S3 HTTP/1.1 transport.
// Mirrors odin/http/model.odin (m_step / m_safe). Covers validation, dial,
// trust or authorized plaintext, send, interim/final head, sink decision,
// fixed bodies, chunk size/data/CRLF, trailers, explicit socket ownership,
// EOF, timeout, bad framing and terminal cleanup. The cap is chosen at init
// from 0 to MAXCAP so the zero cap is explored too. It does not model real
// TLS, OS timing or file behaviour.
module http {
  type Phase =
    | Init | Validated | Dialed | Trusted | Sent | Head | Body
    | Chunk_Size | Chunk_Data | Chunk_Crlf | Trailers | Done | Failed

  type State = {
    phase: Phase,
    cap: int,
    attempts: int,
    authorized: bool,
    tls: bool,
    sent: bool,
    bodyless: bool,
    chunked: bool,
    finalChunk: bool,
    accepted: bool,
    delivered: bool,
    interim: int,
    remaining: int,
    committed: int,
    trailers: int,
    // Socket ownership: `sock` is true while a descriptor is open.
    sock: bool,
    opened: int,
    closed: int
  }

  pure val MAXCAP = 2
  pure val MAX_INTERIM = 2
  pure val MAX_TRAILERS = 2

  var s: State
  // Operation and decoded inputs, recorded for replay against the Odin model.
  var op: str
  var arg: int
  var flag: bool

  pure val INIT: State = {
    phase: Init, cap: 0, attempts: 0, authorized: false, tls: false, sent: false,
    bodyless: false, chunked: false, finalChunk: false, accepted: false,
    delivered: false, interim: 0, remaining: 0, committed: 0, trailers: 0,
    sock: false, opened: 0, closed: 0
  }

  // Terminal transitions close the socket exactly once, and only if one is open.
  pure def closeTo(x: State, p: Phase): State =
    { ...x, phase: p, sock: false, closed: x.closed + (if (x.sock) 1 else 0) }

  pure def failState(x: State): State = closeTo(x, Failed)
  pure def doneState(x: State): State = closeTo(x, Done)

  pure def moved(x: State, k: int): State =
    { ...x, committed: x.committed + k, remaining: x.remaining - k, delivered: true }

  action init = {
    nondet c = 0.to(MAXCAP).oneOf()
    all {
      s' = { ...INIT, cap: c },
      op' = "init", arg' = c, flag' = false,
    }
  }

  action validateOk = all {
    s.phase == Init,
    s' = { ...s, phase: Validated },
    op' = "Validate_Ok", arg' = 0, flag' = false,
  }

  // No socket exists yet, so nothing is closed.
  action validateBad = all {
    s.phase == Init,
    s' = failState(s),
    op' = "Validate_Bad", arg' = 0, flag' = false,
  }

  action dialTls = all {
    s.phase == Validated,
    s' = { ...s, phase: Dialed, attempts: s.attempts + 1, tls: true, sock: true, opened: s.opened + 1 },
    op' = "Dial_Tls", arg' = 0, flag' = false,
  }

  // Plaintext only after opt-in and a literal loopback target.
  action dialPlainLoopback = all {
    s.phase == Validated,
    s' = { ...s, phase: Trusted, attempts: s.attempts + 1, authorized: true, sock: true, opened: s.opened + 1 },
    op' = "Dial_Plain_Loopback", arg' = 0, flag' = false,
  }

  // Refused before any dial: no attempt and no socket.
  action dialPlainDenied = all {
    s.phase == Validated,
    s' = failState(s),
    op' = "Dial_Plain_Denied", arg' = 0, flag' = false,
  }

  // The attempt was made but no descriptor survived.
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

  // Fixed length n, or bodyless (HEAD, 204, 304) when bl.
  action finalHead(n: int, bl: bool): bool = all {
    s.phase == Sent,
    n >= 0,
    n <= s.cap + 1,
    s' = { ...s, phase: Head, bodyless: bl, chunked: false, remaining: if (bl) 0 else n },
    op' = "Final_Head", arg' = n, flag' = bl,
  }

  action finalHeadChunked = all {
    s.phase == Sent,
    s' = { ...s, phase: Head, bodyless: false, chunked: true, remaining: 0 },
    op' = "Final_Head_Chunked", arg' = 0, flag' = false,
  }

  action reject = all {
    s.phase == Head,
    s' = failState(s),
    op' = "Reject", arg' = 0, flag' = false,
  }

  action accept = all {
    s.phase == Head,
    s' =
      if (s.chunked) { ...s, phase: Chunk_Size, accepted: true }
      else if (s.remaining > s.cap) failState(s)
      else if (s.remaining == 0) { ...doneState(s), accepted: true }
      else { ...s, phase: Body, accepted: true },
    op' = "Accept", arg' = 0, flag' = false,
  }

  // Payload of a fixed body or of the current chunk.
  action bodyBytes(k: int): bool = all {
    or { s.phase == Body, s.phase == Chunk_Data },
    k >= 1,
    k <= s.remaining,
    k <= s.cap - s.committed,
    s' =
      if (s.remaining - k > 0) moved(s, k)
      else if (s.phase == Body) doneState(moved(s, k))
      else { ...moved(s, k), phase: Chunk_Crlf },
    op' = "Body_Bytes", arg' = k, flag' = false,
  }

  // A chunk-size line. Zero ends the data; a size beyond the cap fails before delivery.
  action chunkSize(n: int): bool = all {
    s.phase == Chunk_Size,
    n >= 0,
    n <= s.cap + 1,
    s' =
      if (n == 0) { ...s, phase: Trailers, finalChunk: true }
      else if (n > s.cap - s.committed) failState(s)
      else { ...s, phase: Chunk_Data, remaining: n },
    op' = "Chunk_Size_Line", arg' = n, flag' = false,
  }

  action chunkCrlf = all {
    s.phase == Chunk_Crlf,
    s' = { ...s, phase: Chunk_Size },
    op' = "Chunk_Crlf", arg' = 0, flag' = false,
  }

  // Trailer fields never count as payload progress.
  action trailerField = all {
    s.phase == Trailers,
    s.trailers < MAX_TRAILERS,
    s' = { ...s, trailers: s.trailers + 1 },
    op' = "Trailer_Field", arg' = 0, flag' = false,
  }

  // The only successful end of a chunked body.
  action trailerEnd = all {
    s.phase == Trailers,
    s' = doneState(s),
    op' = "Trailer_End", arg' = 0, flag' = false,
  }

  action badFraming = all {
    or {
      s.phase == Sent, s.phase == Head, s.phase == Body, s.phase == Chunk_Size,
      s.phase == Chunk_Data, s.phase == Chunk_Crlf, s.phase == Trailers,
    },
    s' = failState(s),
    op' = "Bad_Framing", arg' = 0, flag' = false,
  }

  // EOF and timeout only exist once a socket is open.
  action eof = all {
    s.sock,
    s' = failState(s),
    op' = "Eof", arg' = 0, flag' = false,
  }

  action timeout = all {
    s.sock,
    s' = failState(s),
    op' = "Timeout", arg' = 0, flag' = false,
  }

  action step = any {
    validateOk, validateBad, dialTls, dialPlainLoopback, dialPlainDenied, dialFail,
    trustOk, trustBad, sendDone, interimHead, finalHeadChunked, reject, accept,
    chunkCrlf, trailerField, trailerEnd, badFraming, eof, timeout,
    nondet n = 0.to(MAXCAP + 1).oneOf()
    nondet bl = Set(true, false).oneOf()
    finalHead(n, bl),
    nondet k = 1.to(MAXCAP).oneOf()
    bodyBytes(k),
    nondet m = 0.to(MAXCAP + 1).oneOf()
    chunkSize(m),
  }

  def terminal(x: State): bool = x.phase == Done or x.phase == Failed

  val safe = and {
    not(s.sent and not(s.authorized)),    // no unauthorized send
    s.attempts <= 1,                      // at most one attempt
    not(s.delivered and not(s.accepted)), // no delivery before acceptance
    not(s.bodyless and s.delivered),      // none on HEAD/204/304
    s.cap >= 0 and s.cap <= MAXCAP,
    s.committed >= 0 and s.committed <= s.cap,
    s.remaining >= 0,
    s.trailers >= 0 and s.trailers <= MAX_TRAILERS,
    s.opened <= 1 and s.closed <= s.opened,
    s.sock implies (s.opened == 1 and s.closed == 0),
    terminal(s) implies (not(s.sock) and s.closed == s.opened),
    not(terminal(s)) implies (s.closed == 0),
    (s.phase == Trailers) implies s.finalChunk,
    // Success only at a valid boundary: a complete fixed body or the final
    // chunk, its trailers and the closing blank line.
    (s.phase == Done) implies (s.remaining == 0 and s.accepted and s.sent and (s.chunked implies s.finalChunk)),
  }
}
