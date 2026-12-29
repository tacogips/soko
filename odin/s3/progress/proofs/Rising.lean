import Progress

/-! Theorems about the extracted `odin/s3/progress`. That the client offers its count of
acknowledged bytes, and calls the hook exactly when `offer` says so, is outside of them. -/
namespace Progress

theorem offer_exact (s : State) (done total : UInt64) :
    offer s done total =
      if s.reported < done ∧ done ≤ total then ({ reported := done }, true) else (s, false) := by
  simp only [offer, Id.run, pure]
  by_cases h1 : done ≤ s.reported <;> by_cases h2 : total < done <;>
    simp_all [UInt64.lt_iff_toNat_lt, UInt64.le_iff_toNat_le] <;> omega

/-- The counts that the caller hears, each with the total of its offer. -/
def heard : State → List (UInt64 × UInt64) → List (UInt64 × UInt64)
  | _, [] => []
  | s, (d, t) :: l =>
    match offer s d t with
    | (s', true) => (d, t) :: heard s' l
    | (s', false) => heard s' l

theorem heard_above (l : List (UInt64 × UInt64)) (s : State) :
    ∀ x ∈ heard s l, s.reported < x.1 := by
  induction l generalizing s with
  | nil => simp [heard]
  | cons a l ih =>
    obtain ⟨d, t⟩ := a
    intro x hx
    by_cases h : s.reported < d ∧ d ≤ t
    · simp only [heard, offer_exact, ite_eq_left h, List.mem_cons] at hx
      rcases hx with hx | hx
      · subst hx; exact h.1
      · exact UInt64.lt_trans h.1 (ih _ x hx)
    · simp only [heard, offer_exact, ite_eq_right h] at hx
      exact ih s x hx

/-- U4: whatever counts are offered, in any order and any number of times, what the caller hears
rises strictly. -/
theorem heard_rises (l : List (UInt64 × UInt64)) (s : State) :
    (heard s l).Pairwise (fun a b => a.1 < b.1) := by
  induction l generalizing s with
  | nil => simp [heard]
  | cons a l ih =>
    obtain ⟨d, t⟩ := a
    by_cases h : s.reported < d ∧ d ≤ t
    · simp only [heard, offer_exact, ite_eq_left h, List.pairwise_cons]
      exact ⟨fun x hx => heard_above l _ x hx, ih _⟩
    · simp only [heard, offer_exact, ite_eq_right h]
      exact ih s

/-- U4: and never passes the total that came with it. Nothing is invented: it was offered. -/
theorem heard_within (l : List (UInt64 × UInt64)) (s : State) :
    ∀ x ∈ heard s l, x.1 ≤ x.2 ∧ x ∈ l := by
  induction l generalizing s with
  | nil => simp [heard]
  | cons a l ih =>
    obtain ⟨d, t⟩ := a
    intro x hx
    by_cases h : s.reported < d ∧ d ≤ t
    · simp only [heard, offer_exact, ite_eq_left h, List.mem_cons] at hx
      rcases hx with hx | hx
      · subst hx; exact ⟨h.2, List.mem_cons_self⟩
      · exact ⟨(ih _ x hx).1, List.mem_cons_of_mem _ (ih _ x hx).2⟩
    · simp only [heard, offer_exact, ite_eq_right h] at hx
      exact ⟨(ih s x hx).1, List.mem_cons_of_mem _ (ih s x hx).2⟩

/-- A rule that stays silent fails this: a count above all earlier ones, within its total, is heard. -/
theorem new_is_heard (s : State) (d t : UInt64) (l : List (UInt64 × UInt64))
    (h : s.reported < d ∧ d ≤ t) : (d, t) ∈ heard s ((d, t) :: l) := by
  simp [heard, offer_exact, h]

end Progress
