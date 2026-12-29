/-
Standalone proofs for the pure algorithms of odin/s3 (design.md, "Verification
obligations"). No runtime linkage, no `sorry`, no `admit`, no new axioms.

Scope: natural-number models of
  1. range resolution (range.odin: resolve_range). This covers only the model below. The
     shipped arithmetic is proved in ../../decimal/proofs/Reading.lean,
  2. the remaining-budget guard (page.odin: budget_ok). This covers only the model below. The
     shipped guard and the whole page decision are proved in ../pages/proofs,
  3. the checked decimal digit step (meta.odin: parse_u64_dec). This too covers only the
     model; the shipped step is proved in the same file,
  4. the page/retry exchange bound (page.odin and machine.odin: run). This covers only the
     model below. The retry policy is proved on the shipped code in ../retry/proofs, and
     ../replay counts the exchanges of the real client.
Signing, XML parsing, HTTP framing and OS behaviour are outside these theorems.
The Odin tests mirror the boundary vectors (zero, maximum, first overflow).

Check: lean odin/s3/proofs/Verified.lean
-/

namespace S3

/-! ## Minimum with a transparent definition -/

def mn (a b : Nat) : Nat := if a ≤ b then a else b

theorem mn_le_left (a b : Nat) : mn a b ≤ a := by
  unfold mn; split <;> omega

theorem mn_le_right (a b : Nat) : mn a b ≤ b := by
  unfold mn; split <;> omega

theorem mn_eq_or (a b : Nat) : mn a b = a ∨ mn a b = b := by
  unfold mn; split
  · exact Or.inl rfl
  · exact Or.inr rfl

theorem le_mn {c a b : Nat} (h1 : c ≤ a) (h2 : c ≤ b) : c ≤ mn a b := by
  unfold mn; split <;> omega

/-! ## 1. Range resolution

`closed f l`  is `bytes=f-l`, `openEnd f` is `bytes=f-`, `suffix n` is `bytes=-n`.
`resolve sp s` is the inclusive `(first, last)` over an object of `s` bytes. -/

inductive RSpec where
  | closed (f l : Nat)
  | openEnd (f : Nat)
  | suffix (n : Nat)

def resolve : RSpec → Nat → Option (Nat × Nat)
  | .closed f l, s =>
      if l < f then none
      else if s = 0 then none
      else if s ≤ f then none
      else some (f, mn l (s - 1))
  | .openEnd f, s =>
      if s = 0 then none
      else if s ≤ f then none
      else some (f, s - 1)
  | .suffix n, s =>
      if n = 0 then none
      else if s = 0 then none
      else some (s - mn n s, s - 1)

/-- A successful resolution satisfies `0 ≤ first ≤ last < size` and a length in `1..size`. -/
theorem resolve_sound (sp : RSpec) (s a b : Nat) (h : resolve sp s = some (a, b)) :
    a ≤ b ∧ b < s ∧ 1 ≤ b - a + 1 ∧ b - a + 1 ≤ s := by
  cases sp with
  | closed f l =>
    unfold resolve at h
    by_cases h1 : l < f
    · simp [h1] at h
    · by_cases h2 : s = 0
      · simp [h1, h2] at h
      · by_cases h3 : s ≤ f
        · simp [h1, h2, h3] at h
        · simp [h1, h2, h3] at h
          obtain ⟨ha, hb⟩ := h
          subst ha; subst hb
          have hr := mn_le_right l (s - 1)
          have hl : f ≤ mn l (s - 1) := le_mn (by omega) (by omega)
          omega
  | openEnd f =>
    unfold resolve at h
    by_cases h2 : s = 0
    · simp [h2] at h
    · by_cases h3 : s ≤ f
      · simp [h2, h3] at h
      · simp [h2, h3] at h
        obtain ⟨ha, hb⟩ := h
        subst ha; subst hb
        omega
  | suffix n =>
    unfold resolve at h
    by_cases h1 : n = 0
    · simp [h1] at h
    · by_cases h2 : s = 0
      · simp [h1, h2] at h
      · simp [h1, h2] at h
        obtain ⟨ha, hb⟩ := h
        subst ha; subst hb
        have hl := mn_le_right n s
        have hr := mn_le_left n s
        have hp : 1 ≤ mn n s := le_mn (by omega) (by omega)
        omega

/-- Closed ranges return exactly the intersection of `[f, l]` with `[0, s-1]`. -/
theorem resolve_closed_exact (f l s : Nat) (h1 : f ≤ l) (h2 : f < s) :
    resolve (.closed f l) s = some (f, mn l (s - 1)) := by
  have h1' : ¬ l < f := by omega
  have h2' : ¬ s = 0 := by omega
  have h3' : ¬ s ≤ f := by omega
  simp [resolve, h1', h2', h3']

/-- Suffix ranges cover the last `min n s` bytes. -/
theorem resolve_suffix_length (n s a b : Nat) (h : resolve (.suffix n) s = some (a, b)) :
    b - a + 1 = mn n s := by
  unfold resolve at h
  by_cases h1 : n = 0
  · simp [h1] at h
  · by_cases h2 : s = 0
    · simp [h1, h2] at h
    · simp [h1, h2] at h
      obtain ⟨ha, hb⟩ := h
      subst ha; subst hb
      have hl := mn_le_right n s
      have hr := mn_le_left n s
      have hp : 1 ≤ mn n s := le_mn (by omega) (by omega)
      omega

/-- Unsatisfiable requests are reported, never clipped into a result. -/
theorem resolve_empty (sp : RSpec) : resolve sp 0 = none := by
  cases sp <;> simp [resolve]

/-- For `u64`-sized objects the computed length also fits in `u64`. -/
theorem resolve_u64 (sp : RSpec) (s a b : Nat) (hs : s < 2 ^ 64)
    (h : resolve sp s = some (a, b)) : b - a + 1 < 2 ^ 64 := by
  have := (resolve_sound sp s a b h).2.2.2
  omega

/-! ## 2. Remaining-budget guard -/

def budgetOk (cap used cost : Nat) : Bool := decide (used ≤ cap ∧ cost ≤ cap - used)

/-- The guard is `used + cost ≤ cap` without ever forming the sum. -/
theorem budget_iff (cap used cost : Nat) (hu : used ≤ cap) :
    (cost ≤ cap - used) ↔ used + cost ≤ cap := by
  omega

theorem budget_ok_iff (cap used cost : Nat) :
    budgetOk cap used cost = true ↔ used ≤ cap ∧ used + cost ≤ cap := by
  unfold budgetOk
  simp only [decide_eq_true_eq]
  constructor
  · intro ⟨h1, h2⟩; exact ⟨h1, by omega⟩
  · intro ⟨h1, h2⟩; exact ⟨h1, by omega⟩

/-- Accepting a charge preserves the invariant `used ≤ cap`. -/
theorem budget_preserves (cap used cost : Nat) (h : budgetOk cap used cost = true) :
    used + cost ≤ cap := ((budget_ok_iff cap used cost).mp h).2

/-- The guard's operands never leave `u64`: `cap - used ≤ cap`. -/
theorem budget_no_overflow (cap used : Nat) (hc : cap < 2 ^ 64) : cap - used < 2 ^ 64 := by
  omega

/-! ## 3. Checked decimal digit step (`parse_u64_dec`) -/

/-- `acc * 10 + d` accepted exactly when it stays within `M`. -/
def stepChk (M a d : Nat) : Option Nat :=
  if a ≤ (M - d) / 10 then some (10 * a + d) else none

theorem guard_iff (M a d : Nat) (_hd : d ≤ 9) (hM : d ≤ M) :
    a ≤ (M - d) / 10 ↔ 10 * a + d ≤ M := by
  omega

theorem stepChk_some (M a d v : Nat) (_hd : d ≤ 9) (hM : d ≤ M) (h : stepChk M a d = some v) :
    v = 10 * a + d ∧ v ≤ M := by
  unfold stepChk at h
  split at h
  · rename_i hg
    cases h
    exact ⟨rfl, by omega⟩
  · cases h

theorem stepChk_none (M a d : Nat) (_hd : d ≤ 9) (hM : d ≤ M) (h : stepChk M a d = none) :
    M < 10 * a + d := by
  unfold stepChk at h
  split at h
  · cases h
  · rename_i hg
    omega

/-- Folding digits left to right yields the exact value or an overflow rejection. -/
def foldDigits (M : Nat) : Nat → List Nat → Option Nat
  | a, [] => some a
  | a, d :: ds =>
      match stepChk M a d with
      | none => none
      | some v => foldDigits M v ds

def digitsVal : Nat → List Nat → Nat
  | a, [] => a
  | a, d :: ds => digitsVal (10 * a + d) ds

/-- With `M ≥ 9` (u64: `2^64 - 1`) an accepted fold is the exact value and within `M`. -/
theorem foldDigits_some (M : Nat) (hM : 9 ≤ M) (ds : List Nat) (hd : ∀ d ∈ ds, d ≤ 9) :
    ∀ (a v : Nat), a ≤ M → foldDigits M a ds = some v → v = digitsVal a ds ∧ v ≤ M := by
  induction ds with
  | nil =>
    intro a v ha h
    simp only [foldDigits] at h
    cases h
    exact ⟨rfl, ha⟩
  | cons d ds ih =>
    intro a v ha h
    simp only [foldDigits] at h
    split at h
    · cases h
    · rename_i w hw
      have hd9 : d ≤ 9 := hd d (by simp)
      have hdM : d ≤ M := by omega
      have hw' := stepChk_some M a d w hd9 hdM hw
      have hds : ∀ x ∈ ds, x ≤ 9 := fun x hx => hd x (by simp [hx])
      have hrec := ih hds w v hw'.2 h
      show v = digitsVal (10 * a + d) ds ∧ v ≤ M
      rw [← hw'.1]
      exact hrec

/-! ## 4. Exchange bound

`P` pages, `R` retries per request. An attempt spends one exchange on the current
page. `advance` charges an accepted page and resets the per-page attempts. -/

structure St where
  pages : Nat
  tries : Nat
  total : Nat

inductive Step (P R : Nat) : St → St → Prop
  | attempt (s : St) : s.tries < R + 1 → s.pages < P →
      Step P R s { s with tries := s.tries + 1, total := s.total + 1 }
  | advance (s : St) : 0 < s.tries → s.pages + 1 ≤ P →
      Step P R s { pages := s.pages + 1, tries := 0, total := s.total }

inductive Reach (P R : Nat) : St → Prop
  | init : Reach P R ⟨0, 0, 0⟩
  | step {s t : St} : Reach P R s → Step P R s t → Reach P R t

def Inv (P R : Nat) (s : St) : Prop :=
  s.total ≤ s.pages * (R + 1) + s.tries ∧ s.tries ≤ R + 1 ∧ s.pages ≤ P ∧
    (0 < s.tries → s.pages < P)

theorem inv_reach (P R : Nat) (s : St) (h : Reach P R s) : Inv P R s := by
  induction h with
  | init => simp [Inv]
  | @step s' _ _ hs ih =>
    obtain ⟨i1, i2, i3, i4⟩ := ih
    cases hs with
    | attempt g1 g2 =>
      dsimp only [Inv]
      refine ⟨by omega, by omega, by omega, fun _ => by omega⟩
    | advance g1 g2 =>
      dsimp only [Inv]
      have hm : (s'.pages + 1) * (R + 1) = s'.pages * (R + 1) + (R + 1) := by
        rw [Nat.add_mul, Nat.one_mul]
      refine ⟨by omega, by omega, by omega, fun h => by omega⟩

/-- At most `P * (R + 1)` exchanges, with the page and retry counters kept separate
so the product is only formed for the final bound. -/
theorem exchange_bound (P R : Nat) (s : St) (h : Reach P R s) : s.total ≤ P * (R + 1) := by
  obtain ⟨i1, i2, i3, i4⟩ := inv_reach P R s h
  by_cases ht : s.tries = 0
  · have hm : s.pages * (R + 1) ≤ P * (R + 1) := Nat.mul_le_mul_right _ i3
    omega
  · have hp : s.pages + 1 ≤ P := by have := i4 (by omega); omega
    have hm : (s.pages + 1) * (R + 1) ≤ P * (R + 1) := Nat.mul_le_mul_right _ hp
    have hs : (s.pages + 1) * (R + 1) = s.pages * (R + 1) + (R + 1) := by
      rw [Nat.add_mul, Nat.one_mul]
    omega

/-- The page budget is never exceeded: no request starts once `pages = P`. -/
theorem pages_bounded (P R : Nat) (s : St) (h : Reach P R s) : s.pages ≤ P :=
  (inv_reach P R s h).2.2.1

end S3
