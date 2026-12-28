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
// Run mise run test:signing for invariant sampling and deterministic witnesses.
module sigv4 {
  pure val OPS = Set("sign_headers", "presign")
  pure val HOSTS = Set("supplied", "derived", "none")
  pure val EXPIRY = Set("valid", "zero", "too_large")
  pure val PAYLOADS = Set("body", "digest", "unsigned", "streaming")
  pure val MAX_CALLS = 3

  // The action that produced each state. A typed replay driver decodes it from
  // the ITF trace and applies only these inputs to the Odin package.
  type Action =
    | Init
    | Validate({ o: str, valid: bool, tok: bool, host: str, exp: str,
                 prior: bool, pay: str, hid: int })
    | Canonicalize
    | StripAuth
    | ComputeFail
    | Sign
    | Finish
    | Reset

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

  // The action that produced this state.
  var last: Action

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
    last' = Init,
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
    validateInput(o, valid, tok, host, exp, prior, pay, hid)
  }

  action validateInput(o: str, valid: bool, tok: bool, host: str, exp: str,
                       prior: bool, pay: str, hid: int): bool = all {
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
      last' = Validate({ o: o, valid: valid, tok: tok, host: host, exp: exp,
                         prior: prior, pay: pay, hid: hid }),
    }

  // The token, host and payload line are fixed before any bytes are signed.
  // Prior Authorization fields are removed and X-Amz-Signature is omitted, so
  // the signature never signs itself.
  action canonicalize = all {
    phase == "validated",
    phase' = "canonical",
    canon_token' = in_token,
    // Canonical bytes start from the caller's head, so a prior Authorization
    // field is present until strip_auth removes it. A presigned URL has no
    // caller head; its query never carries X-Amz-Signature.
    canon_has_signature' = (in_prior_auth and op == "sign_headers"),
    digest' = 0,
    result' = "none",
    out_token' = false,
    keep_inputs,
    keep_calls,
    last' = Canonicalize,
  }

  // Prior Authorization fields are dropped (and X-Amz-Signature is never put
  // in a presigned query) before any bytes are signed.
  action strip_auth = all {
    phase == "canonical",
    canon_has_signature,
    phase' = "canonical",
    canon_has_signature' = false,
    canon_token' = canon_token,
    digest' = 0,
    result' = "none",
    out_token' = false,
    keep_inputs,
    keep_calls,
    last' = StripAuth,
  }

  // Allocation or length-overflow failure after validation, including the
  // allocations that follow signing (Authorization buffer, header clone, URL).
  action compute_fail = all {
    or { phase == "validated", phase == "canonical", phase == "signed" },
    phase' = "rejected",
    canon_token' = false,
    canon_has_signature' = false,
    digest' = 0,
    result' = "none",
    out_token' = false,
    keep_inputs,
    keep_calls,
    last' = ComputeFail,
  }

  action sign = all {
    phase == "canonical",
    not(canon_has_signature),
    phase' = "signed",
    // The digest depends on the token, so it must have participated.
    digest' = if (canon_token) 2 else 1,
    canon_token' = canon_token,
    canon_has_signature' = canon_has_signature,
    result' = "none",
    out_token' = false,
    keep_inputs,
    keep_calls,
    last' = Sign,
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
    last' = Finish,
  }

  // Resets clear all per-call state. Only the call counter and the witness
  // bookkeeping cross a reset.
  action reset = all {
    or { phase == "returned", phase == "rejected" },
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
    calls' = if (calls < MAX_CALLS) calls + 1 else calls,
    prev_returned_token' = if (phase == "returned") in_token else prev_returned_token,
    last' = Reset,
  }

  action step = any {
    validate,
    canonicalize,
    strip_auth,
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

  // The caller's head is never modified by any phase. No action here writes it, so
  // this says little about the model: the evidence is the replay, which compares
  // the real head with a copy.
  val inv_head_preserved: bool =
    phase != "init" implies head_id == orig_head

  // A supplied token participates before signing, and only then.
  val inv_token_before_signing: bool =
    (phase == "signed" or phase == "returned") implies
      (canon_token == in_token and digest == (if (in_token) 2 else 1))

  // The signature never signs itself.
  val inv_no_self_signature: bool =
    (phase == "signed" or phase == "returned") implies not(canon_has_signature)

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
  // A caller head that carried an Authorization is stripped, signed and returned.
  val witness_prior_auth_stripped: bool =
    not(phase == "returned" and in_prior_auth and not(canon_has_signature))
  // A call with a token returns, then a later call without a token returns.
  val witness_token_then_no_token: bool =
    not(phase == "returned" and not(in_token) and prev_returned_token)

  // Exercise the same transition relation as step without relying on the
  // probability of two successful calls in a row.
  run tokenIsolationTest = init
    .then(validateInput("sign_headers", true, true, "derived", "valid", true, "body", 1))
    .then(canonicalize).then(strip_auth).then(sign).then(finish)
    .expect(inv_all and not(witness_head_returned) and not(witness_prior_auth_stripped))
    .then(reset)
    .then(validateInput("presign", true, false, "supplied", "valid", false, "unsigned", 2))
    .then(canonicalize).then(sign).then(finish)
    .expect(inv_all and not(witness_url_returned) and not(witness_token_then_no_token))

  run expiryTest = init
    .then(validateInput("presign", true, true, "derived", "zero", false, "unsigned", 1))
    .expect(inv_all and not(witness_rejected))

  // The token of a presigned URL is signed and part of the URL.
  run presignTokenTest = init
    .then(validateInput("presign", true, true, "derived", "valid", false, "unsigned", 1))
    .then(canonicalize).then(sign).then(finish)
    .expect(inv_all and result == "url" and out_token and digest == 2)

  run postSignFailureTest = init
    .then(validateInput("sign_headers", true, true, "supplied", "valid", false, "digest", 3))
    .then(canonicalize).then(sign).then(compute_fail)
    .expect(inv_all and not(witness_rejected))

  // ---- Wrong rules: each breaks the named invariant ----

  // Every variable of the call; the rest stays.
  action bent(ph: str, h: int, ct: bool, cs: bool, d: int, r: str, o: bool): bool = all {
    phase' = ph, op' = op, in_valid' = in_valid, in_token' = in_token, in_host' = in_host,
    in_expiry' = in_expiry, in_prior_auth' = in_prior_auth, in_payload' = in_payload,
    head_id' = h, orig_head' = orig_head, canon_token' = ct, canon_has_signature' = cs,
    digest' = d, result' = r, out_token' = o, keep_calls, last' = last,
  }
  action call(o: str, tok: bool, prior: bool): bool = validateInput(o, true, tok, "derived", "valid", prior, "body", 1)

  run wrong_early_result_run = init.then(call("sign_headers", true, false)).then(canonicalize)
    .then(bent("signed", 1, true, false, 2, "head", false)).expect(not(inv_result_only_when_returned))
  run wrong_kind_run = init.then(call("sign_headers", true, false)).then(canonicalize).then(sign)
    .then(bent("returned", 1, true, false, 2, "url", true)).expect(not(inv_result_matches_op))
  run wrong_partial_run = init.then(call("sign_headers", true, false)).then(canonicalize).then(sign)
    .then(bent("rejected", 1, false, false, 2, "none", false)).expect(not(inv_rejected_is_empty))
  run wrong_writes_head_run = init.then(call("sign_headers", true, true)).then(canonicalize)
    .then(bent("canonical", 2, true, false, 0, "none", false)).expect(not(inv_head_preserved))
  run wrong_token_late_run = init.then(call("presign", true, false))
    .then(bent("canonical", 1, false, false, 0, "none", false)).then(sign)
    .expect(not(inv_token_before_signing))
  run wrong_signs_itself_run = init.then(call("sign_headers", false, true)).then(canonicalize)
    .then(bent("signed", 1, false, true, 1, "none", false)).expect(not(inv_no_self_signature))
  run wrong_leak_run = init.then(call("presign", true, false)).then(canonicalize).then(sign).then(finish).then(reset)
    .then(call("presign", false, false)).then(canonicalize).then(sign)
    .then(bent("returned", 1, false, false, 1, "url", prev_returned_token)).expect(not(inv_token_not_leaked))
  run wrong_reset_run = init.then(call("presign", true, false)).then(compute_fail)
    .then(bent("init", 0, false, false, 0, "none", false)).expect(not(inv_reset_clean))
  run wrong_lenient_run = init.then(validateInput("presign", false, true, "derived", "valid", false, "body", 1))
    .then(bent("validated", 1, false, false, 0, "none", false)).expect(not(inv_valid_before_canonical))
}
