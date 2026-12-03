/-!
Formal specification and proofs for RFC 9110 Section 13 HTTP conditional request evaluation:
- Strong ETag comparison for `If-Match` (rejects weak ETags)
- Weak ETag comparison for `If-None-Match` (matches weak and strong ETags with equal opaque-tag)
- ETag lists and wildcard `*` on both existing and missing objects
- Date-header precedence (`If-Unmodified-Since`, `If-Modified-Since`)
- Version-pinned parallel read soundness for `soko-client`
-/

namespace Soko.Conditional

inductive HttpMethod where
  | get
  | head
  | put
  | delete
  deriving Repr, DecidableEq

/-- An HTTP entity-tag (`W/"..."` when `weak = true`, `"..."` when `weak = false`). -/
structure ETag where
  weak : Bool
  opaqueTag : String
  deriving Repr, DecidableEq

inductive ETagListCondition where
  | wildcard
  | tags (items : List ETag)
  deriving Repr, DecidableEq

inductive ConditionalOutcome where
  | proceed
  | notModified304
  | preconditionFailed412
  deriving Repr, DecidableEq

/-- RFC 9110 §8.8.3.2 strong comparison: neither tag is weak and opaque-tags are equal. -/
def strongEq (a b : ETag) : Bool :=
  !a.weak && !b.weak && decide (a.opaqueTag = b.opaqueTag)

/-- RFC 9110 §8.8.3.2 weak comparison: opaque-tags are equal regardless of weakness. -/
def weakEq (a b : ETag) : Bool :=
  decide (a.opaqueTag = b.opaqueTag)

def matchesIfMatch (cond : ETagListCondition) (current : Option ETag) : Bool :=
  match current with
  | none => false
  | some cur =>
    match cond with
    | .wildcard => true
    | .tags items => items.any (fun t => strongEq t cur)

def matchesIfNoneMatch (cond : ETagListCondition) (current : Option ETag) : Bool :=
  match current with
  | none => false
  | some cur =>
    match cond with
    | .wildcard => true
    | .tags items => items.any (fun t => weakEq t cur)

def isReadMethod (m : HttpMethod) : Bool :=
  match m with
  | .get | .head => true
  | .put | .delete => false

def evalStep1Failed
    (currentETag : Option ETag)
    (lastModified : Option Nat)
    (ifMatch : Option ETagListCondition)
    (ifUnmodifiedSince : Option Nat) : Bool :=
  match ifMatch with
  | some cond => !matchesIfMatch cond currentETag
  | none =>
    match ifUnmodifiedSince, lastModified with
    | some threshold, some lm => decide (lm > threshold)
    | _, _ => false

def evalStep2
    (method : HttpMethod)
    (currentETag : Option ETag)
    (lastModified : Option Nat)
    (ifNoneMatch : Option ETagListCondition)
    (ifModifiedSince : Option Nat) : ConditionalOutcome :=
  match ifNoneMatch with
  | some cond =>
    if matchesIfNoneMatch cond currentETag then
      if isReadMethod method then .notModified304 else .preconditionFailed412
    else
      .proceed
  | none =>
    if isReadMethod method then
      match ifModifiedSince, lastModified with
      | some threshold, some lm =>
        if lm ≤ threshold then .notModified304 else .proceed
      | _, _ => .proceed
    else
      .proceed

/--
RFC 9110 §13.2.2 full precondition evaluation order:
1. `If-Match` (strong); else if absent, `If-Unmodified-Since` (against `lastModified`).
2. `If-None-Match` (weak); else if absent and GET/HEAD, `If-Modified-Since`.
-/
def evalConditional
    (method : HttpMethod)
    (currentETag : Option ETag)
    (lastModified : Option Nat)
    (ifMatch : Option ETagListCondition)
    (ifUnmodifiedSince : Option Nat)
    (ifNoneMatch : Option ETagListCondition)
    (ifModifiedSince : Option Nat) : ConditionalOutcome :=
  if evalStep1Failed currentETag lastModified ifMatch ifUnmodifiedSince then
    .preconditionFailed412
  else
    evalStep2 method currentETag lastModified ifNoneMatch ifModifiedSince

/-- Strong `If-Match` rejects a weak server ETag even when the opaque tag string matches. -/
theorem ifMatch_strong_rejects_weak
    (method : HttpMethod) (tag : String) (lm : Option Nat)
    (ius : Option Nat) (inm : Option ETagListCondition) (ims : Option Nat) :
    evalConditional method (some ⟨true, tag⟩) lm (some (.tags [⟨false, tag⟩])) ius inm ims =
      .preconditionFailed412 := by
  simp only [evalConditional, evalStep1Failed, matchesIfMatch, strongEq, List.any]
  rfl

/-- Weak `If-None-Match` matches a weak ETag on `GET`/`HEAD` and returns `304 Not Modified`. -/
theorem ifNoneMatch_weak_read_304
    {method : HttpMethod} (hRead : method = .get ∨ method = .head)
    (tag : String) (lm : Option Nat) (ims : Option Nat) :
    evalConditional method (some ⟨true, tag⟩) lm none none (some (.tags [⟨false, tag⟩])) ims =
      .notModified304 := by
  rcases hRead with rfl | rfl <;>
    simp [evalConditional, evalStep1Failed, evalStep2, matchesIfNoneMatch, weakEq, isReadMethod]

/-- Weak `If-None-Match` matches on `PUT`/`DELETE` and returns `412 Precondition Failed`. -/
theorem ifNoneMatch_weak_write_412
    {method : HttpMethod} (hWrite : method = .put ∨ method = .delete)
    (tag : String) (lm : Option Nat) (ims : Option Nat) :
    evalConditional method (some ⟨true, tag⟩) lm none none (some (.tags [⟨false, tag⟩])) ims =
      .preconditionFailed412 := by
  rcases hWrite with rfl | rfl <;>
    simp [evalConditional, evalStep1Failed, evalStep2, matchesIfNoneMatch, weakEq, isReadMethod]

/-- Any `If-Match` precondition (including `*`) on a missing object fails with `412`. -/
theorem ifMatch_missing_object_412
    (method : HttpMethod) (cond : ETagListCondition)
    (ius : Option Nat) (inm : Option ETagListCondition) (ims : Option Nat) :
    evalConditional method none none (some cond) ius inm ims = .preconditionFailed412 := by
  simp [evalConditional, evalStep1Failed, matchesIfMatch]

/-- `If-None-Match: *` on a missing object proceeds (enabling conditional create-if-absent `PUT`). -/
theorem ifNoneMatch_wildcard_missing_proceeds
    (method : HttpMethod) (ims : Option Nat) :
    evalConditional method none none none none (some .wildcard) ims = .proceed := by
  simp [evalConditional, evalStep1Failed, evalStep2, matchesIfNoneMatch]

/-- `If-None-Match: *` on an existing object returns `412` on writes (`PUT`/`DELETE`). -/
theorem ifNoneMatch_wildcard_existing_write_412
    {method : HttpMethod} (hWrite : method = .put ∨ method = .delete)
    (cur : ETag) (lm : Option Nat) (ims : Option Nat) :
    evalConditional method (some cur) lm none none (some .wildcard) ims = .preconditionFailed412 := by
  rcases hWrite with rfl | rfl <;>
    simp [evalConditional, evalStep1Failed, evalStep2, matchesIfNoneMatch, isReadMethod]

/-- `If-None-Match` takes precedence over `If-Modified-Since` when present and non-matching. -/
theorem ifNoneMatch_overrides_ifModifiedSince
    {curTag otherTag : String} (hne : otherTag ≠ curTag) (lm threshold : Nat) :
    evalConditional .get (some ⟨false, curTag⟩) (some lm) none none
      (some (.tags [⟨false, otherTag⟩])) (some threshold) = .proceed := by
  simp [evalConditional, evalStep1Failed, evalStep2, matchesIfNoneMatch, weakEq, hne]

/--
Version-pinned parallel range reads (`GET` with strong `If-Match: <expected>`) proceed
if and only if the object exists with a strong ETag equal to `expected`.
-/
theorem version_pinned_read_proceeds_iff
    (current : Option ETag) (lm : Option Nat) (expected : String) :
    evalConditional .get current lm (some (.tags [⟨false, expected⟩])) none none none = .proceed ↔
      current = some ⟨false, expected⟩ := by
  cases current with
  | none =>
    simp [evalConditional, evalStep1Failed, matchesIfMatch]
  | some cur =>
    cases cur with
    | mk weak tag =>
      cases weak with
      | true =>
        simp [evalConditional, evalStep1Failed, matchesIfMatch, strongEq]
      | false =>
        by_cases h : expected = tag
        · subst h
          simp [evalConditional, evalStep1Failed, evalStep2, matchesIfMatch, strongEq, isReadMethod]
        · have hne : tag ≠ expected := fun heq => h heq.symm
          simp [evalConditional, evalStep1Failed, matchesIfMatch, strongEq, h, hne]

inductive IfRangeHeader where
  | etag (tag : ETag)
  | httpDate (date : Nat)
  deriving Repr, DecidableEq

inductive IfRangeOutcome where
  | applyRange
  | fullObject200
  deriving Repr, DecidableEq

/-- Dates authorize a range only when their validator is known to be strong. -/
def evalIfRange (header : IfRangeHeader) (currentEtag : ETag)
    (lastModified : Nat) (dateIsStrong : Bool) : IfRangeOutcome :=
  match header with
  | .etag tag => if strongEq tag currentEtag then .applyRange else .fullObject200
  | .httpDate date =>
    if dateIsStrong && decide (date = lastModified) then .applyRange else .fullObject200

theorem ifRange_strong_etag_match_applies_range (tag : String) (lm : Nat) (strong : Bool) :
    evalIfRange (.etag ⟨false, tag⟩) ⟨false, tag⟩ lm strong = .applyRange := by
  simp [evalIfRange, strongEq]

theorem ifRange_weak_etag_falls_back_200 (tag : String) (current : ETag)
    (lm : Nat) (strong : Bool) :
    evalIfRange (.etag ⟨true, tag⟩) current lm strong = .fullObject200 := by
  simp [evalIfRange, strongEq]

theorem ifRange_mismatched_etag_falls_back_200 (tag current : ETag)
    (lm : Nat) (strong : Bool) (h : tag.opaqueTag ≠ current.opaqueTag) :
    evalIfRange (.etag tag) current lm strong = .fullObject200 := by
  simp [evalIfRange, strongEq, h]

theorem ifRange_unproven_date_falls_back_200 (date lm : Nat) (current : ETag) :
    evalIfRange (.httpDate date) current lm false = .fullObject200 := by
  simp [evalIfRange]

theorem ifRange_strong_date_exact_match_applies_range (date lm : Nat) (current : ETag) :
    evalIfRange (.httpDate date) current lm true = .applyRange ↔ date = lm := by
  simp [evalIfRange]

end Soko.Conditional
