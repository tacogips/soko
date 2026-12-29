import Delivery

/-! Theorems about the extracted `odin/s3/delivery`: what a caller was given over one accepted
answer. The requests, the hooks and the repeats are outside. -/
namespace Delivery

/-- What the client does with a state, in any order. -/
inductive Op
  | tell
  | give (n : UInt64)
  | stop

/-- The state, the pieces that were given (newest first) and how often the caller was told. -/
structure Log where
  s : State
  given : List Nat
  tells : Nat

def act (g : Log) : Op → Log
  | .tell => { g with s := (tell g.s).1, tells := if (tell g.s).2 then g.tells + 1 else g.tells }
  | .give n => { g with
      s := (give g.s n).1, given := if (give g.s n).2 then n.toNat :: g.given else g.given }
  | .stop => { g with s := stop g.s }

def after (limit : UInt64) (exact : Bool) (l : List Op) : Log :=
  l.foldl act ⟨accept limit exact, [], 0⟩

/-- A piece is given exactly when the caller was told, did not stop and has room for it. -/
theorem give_exact (s : State) (n : UInt64) :
    give s n = if s.told = true ∧ s.stopped = false ∧ n ≤ s.limit - s.delivered
      then ({ s with delivered := s.delivered + n }, true) else (s, false) := by
  cases h1 : s.told <;> cases h2 : s.stopped <;> by_cases h3 : n ≤ s.limit - s.delivered <;>
    simp [give, fits, Id.run, pure, h1, h2, h3]

structure Good (limit : UInt64) (exact : Bool) (g : Log) : Prop where
  same : g.s.limit = limit
  kind : g.s.exact = exact
  room : g.s.delivered.toNat ≤ limit.toNat
  sum : g.s.delivered.toNat = g.given.sum
  tells : g.tells = if g.s.told then 1 else 0
  first : g.given ≠ [] → g.s.told = true

theorem good_act (limit : UInt64) (exact : Bool) (g : Log) (h : Good limit exact g) (o : Op) :
    Good limit exact (act g o) := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  cases o with
  | tell =>
    cases ht : g.s.told <;> cases hs : g.s.stopped <;>
      simp [act, tell, Id.run, pure, ht, hs] <;>
      constructor <;> simp_all
  | give n =>
    simp only [act, give_exact]
    split
    · rename_i hc
      obtain ⟨c1, _, c3⟩ := hc
      have hsub : (g.s.limit - g.s.delivered).toNat = limit.toNat - g.s.delivered.toNat := by
        rw [UInt64.toNat_sub_of_le _ _ (by rw [UInt64.le_iff_toNat_le, h1]; exact h3), h1]
      have hn : n.toNat ≤ limit.toNat - g.s.delivered.toNat := by
        rw [← hsub]; exact UInt64.le_iff_toNat_le.mp c3
      have hl := limit.toNat_lt
      have hadd : (g.s.delivered + n).toNat = g.s.delivered.toNat + n.toNat := by
        rw [UInt64.toNat_add]; omega
      refine ⟨h1, h2, ?_, ?_, h5, fun _ => c1⟩
      · show (g.s.delivered + n).toNat ≤ _; omega
      · show (g.s.delivered + n).toNat = _
        simp only [ite_true, List.sum_cons]; omega
    · exact ⟨h1, h2, h3, h4, h5, h6⟩
  | stop => exact ⟨h1, h2, h3, h4, h5, h6⟩

theorem good_after (limit : UInt64) (exact : Bool) (l : List Op) :
    Good limit exact (after limit exact l) := by
  have start : Good limit exact ⟨accept limit exact, [], 0⟩ := by
    constructor <;> simp [accept, Id.run, pure]
  have go : ∀ (l : List Op) (g : Log), Good limit exact g → Good limit exact (l.foldl act g) := by
    intro l
    induction l with
    | nil => intro g h; exact h
    | cons o l ih => intro g h; exact ih _ (good_act limit exact g h o)
  exact go l _ start

/-- S1: `delivered` is the sum of the pieces, never wraps and never passes the limit. -/
theorem delivered_exact (limit : UInt64) (exact : Bool) (l : List Op) :
    (after limit exact l).s.delivered.toNat = (after limit exact l).given.sum ∧
      (after limit exact l).given.sum ≤ limit.toNat := by
  have h := good_after limit exact l
  exact ⟨h.sum, h.sum ▸ h.room⟩

/-- The caller is told at most once, and before its first piece. -/
theorem told_once (limit : UInt64) (exact : Bool) (l : List Op) :
    (after limit exact l).tells ≤ 1 ∧
      ((after limit exact l).given ≠ [] → (after limit exact l).tells = 1) := by
  have h := good_after limit exact l
  refine ⟨by rw [h.tells]; split <;> omega, fun hg => by rw [h.tells, h.first hg]; rfl⟩

/-- S4: once stopped, nothing is told or given, and the answer is never whole. -/
theorem stopped_stays (s : State) (n : UInt64) (h : s.stopped = true) :
    tell s = (s, false) ∧ give s n = (s, false) ∧ whole s = false ∧ (stop s).stopped = true := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · simp [tell, Id.run, pure, h]
  · simp [give_exact, h]
  · simp [whole, Id.run, pure, h]
  · simp [stop, Id.run, pure]

/-- S2: with a stated length, `whole` says exactly that the pieces add up to it. -/
theorem whole_exact (limit : UInt64) (l : List Op) :
    whole (after limit true l).s = true ↔
      (after limit true l).s.stopped = false ∧ (after limit true l).given.sum = limit.toNat := by
  have h := good_after limit true l
  rw [← h.sum]
  simp [whole, Id.run, pure, h.kind, h.same, ← UInt64.toNat_inj]

end Delivery
