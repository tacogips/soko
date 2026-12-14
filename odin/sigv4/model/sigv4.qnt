// Control-flow model of one odin/sigv4 signing call.
//
//   init -> validated -> canonical -> signed -> returned
//   validation or computation failure -> rejected
//   reset (from returned or rejected) -> init, clearing all per-call state
//
// The model is independent of the implementation. Digest values are opaque
// integers; only their presence and what they depend on is tracked. Each
// post-state records `op` (initially "init") and the abstract inputs.
//
// Check:    mise exec -- raven-quint check odin/sigv4/model/sigv4.qnt
// Reach:    quint run --max-steps=14 --invariant=<witness> (each witness is
//           expected to be violated; that violation is the reachability proof).
// Keep seeds and traces under .raven/sigv4/.
module sigv4 {
  pure val OPS = Set("sign_headers", "presign")
  pure val HOSTS = Set("supplied", "derived", "none")
  pure val EXPIRY = Set("valid", "zero", "too_large")
  pure val PAYLOADS = Set("body", "digest", "unsigned", "streaming")
  pure val MAX_CALLS = 3

  // Per-call control state.
  var phase: str
  var op: str

  // Abstract inputs, recorded in every post-state.
  var in_valid: bool      // every caller field passed injection and syntax checks
  var in_token: bool      // an STS session token was supplied
  var in_host: str        // "supplied" | "derived" | "none"
  var in_expiry: str      // "valid" | "zero" | "too_large"
  var in_prior_auth: bool // the caller head already carried an Authorization field
  var in_payload: str
  var head_id: int        // identity of the caller's unsigned head
  var orig_head: int      // snapshot taken at validation; must never change

  // Derived per-call state.
  var canon_token: bool       // the token participates in the canonical request
  var canon_has_signature: bool // the canonical bytes contain a signature or Authorization
  var digest: int             // opaque signature; 0 = not computed
  var result: str            // "none" | "head" | "url"
  var out_token: bool        // output carries the token

  // Cross-call bookkeeping used only by reachability witnesses.
  var calls: int
  var prev_returned_token: bool

  def inputs_ok(o: str, valid: bool, host: str, exp: str): bool =
    valid and
    (if (o == "presign") exp == "valid" else host != "none")

  action keep_inputs = all {
    op' = op,
    in_valid' = in_valid,
    in_token' = in_token,
    in_host' = in_host,
    in_expiry' = in_expiry,
    in_prior_auth' = in_prior_auth,
    in_payload' = in_payload,
    head_id' = head_id,
    orig_head' = orig_head,
  }

  action keep_calls = all {
    calls' = calls,
    prev_returned_token' = prev_returned_token,
  }

  action init = all {
    phase' = "init",
    op' = "init",
    in_valid' = false,
    in_token' = false,
    in_host' = "none",
    in_expiry' = "valid",
    in_prior_auth' = false,
    in_payload' = "unsigned",
    head_id' = 0,
    orig_head' = 0,
    canon_token' = false,
    canon_has_signature' = false,
    digest' = 0,
    result' = "none",
    out_token' = false,
    calls' = 0,
    prev_returned_token' = false,
  }

  // The caller chooses inputs; validation runs before anything is replaced.
  action validate = {
    nondet o = OPS.oneOf()
    nondet valid = Set(true, false).oneOf()
    nondet tok = Set(true, false).oneOf()
    nondet host = HOSTS.oneOf()
    nondet exp = EXPIRY.oneOf()
    nondet prior = Set(true, false).oneOf()
    nondet pay = PAYLOADS.oneOf()
    nondet hid = Set(1, 2, 3).oneOf()
    all {
      phase == "init",
      phase' = if (inputs_ok(o, valid, host, exp)) "validated" else "rejected",
      op' = o,
      in_valid' = valid,
      in_token' = tok,
      in_host' = host,
      in_expiry' = exp,
      in_prior_auth' = prior,
      in_payload' = pay,
      head_id' = hid,
      orig_head' = hid,
      canon_token' = false,
      canon_has_signature' = false,
      digest' = 0,
      result' = "none",
      out_token' = false,
      keep_calls,
    }
  }

  // The token, host and payload line are fixed before any bytes are signed.
  // Prior Authorization fields are removed and X-Amz-Signature is omitted, so
  // the signature never signs itself.
  action canonicalize = all {
    phase == "validated",
    phase' = "canonical",
    canon_token' = in_token,
    canon_has_signature' = false,
    digest' = 0,
    result' = "none",
    out_token' = false,
    keep_inputs,
    keep_calls,
  }

  // Allocation or length-overflow failure after validation.
  action compute_fail = all {
    or { phase == "validated", phase == "canonical" },
    phase' = "rejected",
    canon_token' = false,
    canon_has_signature' = false,
    digest' = 0,
    result' = "none",
    out_token' = false,
    keep_inputs,
    keep_calls,
  }

  action sign = all {
    phase == "canonical",
    phase' = "signed",
    // The digest depends on the token, so it must have participated.
    digest' = if (canon_token) 2 else 1,
    canon_token' = canon_token,
    canon_has_signature' = canon_has_signature,
    result' = "none",
    out_token' = false,
    keep_inputs,
    keep_calls,
  }

  action finish = all {
    phase == "signed",
    phase' = "returned",
    result' = if (op == "presign") "url" else "head",
    out_token' = in_token,
    canon_token' = canon_token,
    canon_has_signature' = canon_has_signature,
    digest' = digest,
    keep_inputs,
    keep_calls,
  }

  // Resets clear all per-call state. Only the call counter and the witness
  // bookkeeping cross a reset.
  action reset = all {
    or { phase == "returned", phase == "rejected" },
    calls < MAX_CALLS,
    phase' = "init",
    op' = "init",
    in_valid' = false,
    in_token' = false,
    in_host' = "none",
    in_expiry' = "valid",
    in_prior_auth' = false,
    in_payload' = "unsigned",
    head_id' = 0,
    orig_head' = 0,
    canon_token' = false,
    canon_has_signature' = false,
    digest' = 0,
    result' = "none",
    out_token' = false,
    calls' = calls + 1,
    prev_returned_token' = if (phase == "returned") in_token else prev_returned_token,
  }

  action step = any {
    validate,
    canonicalize,
    compute_fail,
    sign,
    finish,
    reset,
  }

  // ---- Invariants (independent of the implementation) ----

  // Only `returned` exposes a result, and it is exactly one of head or url.
  val inv_result_only_when_returned: bool =
    (result != "none") == (phase == "returned")

  val inv_result_matches_op: bool =
    phase == "returned" implies
      ((op == "presign" and result == "url") or (op == "sign_headers" and result == "head"))

  // A rejected call leaves no output and no partial digest.
  val inv_rejected_is_empty: bool =
    phase == "rejected" implies (result == "none" and digest == 0 and not(out_token))

  // The caller's head is never modified by any phase.
  val inv_head_preserved: bool =
    phase != "init" implies head_id == orig_head

  // A supplied token participates before signing, and only then.
  val inv_token_before_signing: bool =
    (phase == "signed" or phase == "returned") implies
      (canon_token == in_token and digest == (if (in_token) 2 else 1))

  // The signature never signs itself.
  val inv_no_self_signature: bool = not(canon_has_signature)

  // Output carries the token exactly when this call supplied one: no state
  // leaks in from an earlier call.
  val inv_token_not_leaked: bool =
    phase == "returned" implies (out_token == in_token)

  // Reset restores a clean state.
  val inv_reset_clean: bool =
    phase == "init" implies
      (op == "init" and not(in_valid) and not(in_token) and in_host == "none" and
       head_id == 0 and orig_head == 0 and not(canon_token) and digest == 0 and
       result == "none" and not(out_token))

  // Rejections come only from invalid input or a computation failure.
  val inv_valid_before_canonical: bool =
    (phase == "validated" or phase == "canonical" or phase == "signed" or phase == "returned")
      implies in_valid

  val inv_all: bool = and {
    inv_result_only_when_returned,
    inv_result_matches_op,
    inv_rejected_is_empty,
    inv_head_preserved,
    inv_token_before_signing,
    inv_no_self_signature,
    inv_token_not_leaked,
    inv_reset_clean,
    inv_valid_before_canonical,
  }

  // ---- Reachability witnesses: each is expected to be VIOLATED ----

  val witness_head_returned: bool = not(phase == "returned" and result == "head")
  val witness_url_returned: bool = not(phase == "returned" and result == "url")
  val witness_rejected: bool = not(phase == "rejected")
  // A call with a token returns, then a later call without a token returns.
  val witness_token_then_no_token: bool =
    not(phase == "returned" and not(in_token) and prev_returned_token)
}
