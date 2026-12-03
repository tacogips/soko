/-!
Formal specification and proofs for RFC 9110 single-range HTTP `Range: bytes=...`
resolution used by both `soko` (server) and `soko-s3-core` (client).
-/

namespace Soko.ByteRange

/-- Parsed single byte-range specifier from an HTTP `Range: bytes=...` header. -/
inductive RangeSpec where
  | closed (first last : Nat)
  | fromStart (first : Nat)
  | suffix (count : Nat)
  deriving Repr, DecidableEq

/-- A validated, inclusive byte range `[first, last]` against a known object size. -/
structure ResolvedRange where
  first : Nat
  last : Nat
  deriving Repr, DecidableEq

/-- Number of bytes in an inclusive range `[first, last]`. -/
def ResolvedRange.length (r : ResolvedRange) : Nat :=
  r.last - r.first + 1

/--
Resolve a `RangeSpec` against `objectSize` according to RFC 9110 Section 14.1.2.
Returns `none` iff the range is unsatisfiable (HTTP `416 Range Not Satisfiable`).
-/
def resolveRange (spec : RangeSpec) (objectSize : Nat) : Option ResolvedRange :=
  if objectSize = 0 then
    none
  else
    match spec with
    | .closed first last =>
      if first < objectSize ∧ first ≤ last then
        some { first := first, last := min last (objectSize - 1) }
      else
        none
    | .fromStart first =>
      if first < objectSize then
        some { first := first, last := objectSize - 1 }
      else
        none
    | .suffix count =>
      if count = 0 then
        none
      else if count ≥ objectSize then
        some { first := 0, last := objectSize - 1 }
      else
        some { first := objectSize - count, last := objectSize - 1 }

/-- Any resolved range is well-formed (`first ≤ last`) and strictly within `objectSize`. -/
theorem resolveRange_bounds {spec : RangeSpec} {size : Nat} {r : ResolvedRange}
    (h : resolveRange spec size = some r) :
    r.first ≤ r.last ∧ r.last < size := by
  unfold resolveRange at h
  split at h
  · cases h
  · rename_i hne
    cases spec with
    | closed first last =>
      simp only at h
      split at h
      · injection h with hr
        subst hr
        simp only
        omega
      · cases h
    | fromStart first =>
      simp only at h
      split at h
      · injection h with hr
        subst hr
        simp only
        omega
      · cases h
    | suffix count =>
      simp only at h
      split at h
      · cases h
      · split at h
        · injection h with hr
          subst hr
          simp only
          omega
        · injection h with hr
          subst hr
          simp only
          omega

/-- Any resolved range has positive byte length and fits within `[0, size)`. -/
theorem resolveRange_len_pos {spec : RangeSpec} {size : Nat} {r : ResolvedRange}
    (h : resolveRange spec size = some r) :
    0 < r.length ∧ r.first + r.length ≤ size := by
  have hb := resolveRange_bounds h
  unfold ResolvedRange.length
  omega

/-- Empty objects never satisfy any byte-range request (always `416`). -/
theorem resolveRange_empty_none (spec : RangeSpec) :
    resolveRange spec 0 = none := by
  simp [resolveRange]

/-- A closed range starting at or past `objectSize` is rejected (`416`). -/
theorem resolveRange_closed_oob {first last size : Nat} (h : size ≤ first) :
    resolveRange (.closed first last) size = none := by
  unfold resolveRange
  split
  · rfl
  · simp only
    split
    · omega
    · rfl

/-- An inverted closed range (`last < first`) is rejected (`416`). -/
theorem resolveRange_closed_inverted {first last size : Nat} (h : last < first) :
    resolveRange (.closed first last) size = none := by
  unfold resolveRange
  split
  · rfl
  · simp only
    split
    · omega
    · rfl

/-- A closed range ending beyond the object clamps its last byte. -/
theorem resolveRange_closed_clamps_last {first last size : Nat}
    (hfirst : first < size) (hlast : size ≤ last) :
    resolveRange (.closed first last) size = some { first := first, last := size - 1 } := by
  have hne : size ≠ 0 := by omega
  have horder : first ≤ last := by omega
  have hmin : min last (size - 1) = size - 1 := by omega
  simp [resolveRange, hne, hfirst, horder, hmin]

/-- A suffix range of 0 bytes (`bytes=-0`) is rejected (`416`). -/
theorem resolveRange_suffix_zero (size : Nat) :
    resolveRange (.suffix 0) size = none := by
  unfold resolveRange
  split <;> simp

/-- A suffix range larger than or equal to `size` clamps to the entire object `[0, size - 1]`. -/
theorem resolveRange_suffix_clamps {count size : Nat} (hpos : 0 < size) (hge : size ≤ count) :
    resolveRange (.suffix count) size = some { first := 0, last := size - 1 } := by
  unfold resolveRange
  have hne : size ≠ 0 := by omega
  have hcne : count ≠ 0 := by omega
  simp [hne, hcne, hge]

/-- `bytes=0-` on a non-empty object resolves to the exact full object `[0, size - 1]` of length `size`. -/
theorem resolveRange_full_object_identity {size : Nat} (hpos : 0 < size) :
    ∃ r, resolveRange (.fromStart 0) size = some r ∧
      r.first = 0 ∧ r.last = size - 1 ∧ r.length = size := by
  have hne : size ≠ 0 := by omega
  refine ⟨{ first := 0, last := size - 1 }, ?_, rfl, rfl, ?_⟩
  · simp [resolveRange, hne, hpos]
  · simp [ResolvedRange.length]
    omega

/-!
Rust-to-Lean Boundary Obligations (tested in Rust):
- ASCII `Range` header parsing distinguishes malformed syntax / unsupported units (`200`)
  from unsatisfiable valid `bytes=` specifiers (`416`).
- Checked `u64` / `off_t` conversions prevent overflow before invoking resolved range logic.
-/

end Soko.ByteRange
