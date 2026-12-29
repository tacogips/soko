import Layout

/-! Theorems about the extracted `odin/s3/layout`: how an upload is cut into parts. What a part
holds is the subject of `odin/s3/parts`; the options and the client's limits are outside. -/
namespace Layout

/-- `pieces` does not fault and is the only number of parts of this size that covers the length
without an empty one. -/
theorem pieces_exact (n d : UInt64) (hd : 0 < d.toNat) :
    ∃ q, pieces n d = some q ∧ n.toNat ≤ q.toNat * d.toNat ∧
      (∀ k : Nat, n.toNat ≤ k * d.toNat → q.toNat ≤ k) := by
  have h0 : d ≠ 0 := by
    intro e; rw [e] at hd; simp at hd
  have hdm := Nat.div_add_mod n.toNat d.toNat
  have hm := Nat.mod_lt n.toNat hd
  have hc : d.toNat * (n.toNat / d.toNat) = n.toNat / d.toNat * d.toNat := Nat.mul_comm _ _
  have least : ∀ k : Nat, n.toNat ≤ k * d.toNat → n.toNat / d.toNat ≤ k := fun k h =>
    Nat.div_le_of_le_mul (by rw [Nat.mul_comm]; exact h)
  by_cases hr : n % d = 0
  · have hr' : n.toNat % d.toNat = 0 := by rw [← UInt64.toNat_mod, hr]; rfl
    refine ⟨n / d, by simp [pieces, raven_rem_u64, raven_div_u64, h0, hr], ?_, ?_⟩
    · rw [UInt64.toNat_div]; omega
    · rw [UInt64.toNat_div]; exact least
  · have hr' : n.toNat % d.toNat ≠ 0 := by
      intro e; apply hr; apply UInt64.toNat_inj.mp; rw [UInt64.toNat_mod, e]; rfl
    have h64 := n.toNat_lt
    have hone : (1 : UInt64).toNat = 1 := rfl
    have hq : n.toNat / d.toNat ≤ n.toNat := Nat.div_le_self _ _
    have hlt : n.toNat / d.toNat + 1 < 2 ^ 64 := by
      rcases Nat.lt_or_ge 1 d.toNat with e | e
      · have : n.toNat / d.toNat < n.toNat ∨ n.toNat = 0 := by
          rcases Nat.eq_zero_or_pos n.toNat with z | z
          · exact Or.inr z
          · exact Or.inl (Nat.div_lt_self z e)
        rcases this with h | h
        · omega
        · rw [h] at hr'; simp at hr'
      · have : d.toNat = 1 := by omega
        rw [this] at hr'; omega
    have hv : (n / d + 1).toNat = n.toNat / d.toNat + 1 := by
      rw [UInt64.toNat_add, UInt64.toNat_div, hone]; exact Nat.mod_eq_of_lt hlt
    refine ⟨n / d + 1, by simp [pieces, raven_rem_u64, raven_div_u64, h0, hr], ?_, ?_⟩
    · rw [hv, Nat.succ_mul]; omega
    · intro k hk
      rw [hv]
      rcases Nat.lt_or_ge (n.toNat / d.toNat) k with h | h
      · exact h
      · have := Nat.mul_le_mul_right d.toNat h
        omega

/-- What the caller promises. -/
def Asked (length wanted most : UInt64) : Prop := 0 < length.toNat ∧ 0 < wanted.toNat ∧ 0 < most.toNat

/-- `choose` in one line: the smallest size that is at least `wanted` and needs at most `most`
parts, refused exactly when it is longer than `longest`. -/
theorem choose_eq (length wanted most longest : UInt64) (h : Asked length wanted most) :
    ∃ s : UInt64, wanted.toNat ≤ s.toNat ∧ length.toNat ≤ most.toNat * s.toNat ∧
      (∀ d : Nat, wanted.toNat ≤ d → length.toNat ≤ most.toNat * d → s.toNat ≤ d) ∧
      ((longest.toNat < s.toNat ∧ choose length wanted most longest = some ⟨0, 0, false⟩) ∨
       (s.toNat ≤ longest.toNat ∧ ∃ c, pieces length s = some c ∧
          choose length wanted most longest = some ⟨s, c, true⟩)) := by
  obtain ⟨_, hw, hm⟩ := h
  obtain ⟨q, hq, hup, hleast⟩ := pieces_exact length most hm
  have finish : ∀ s : UInt64, 0 < s.toNat →
      choose length wanted most longest =
        (if s > longest then some ⟨0, 0, false⟩ else (pieces length s).bind fun c => some ⟨s, c, true⟩) →
      ((longest.toNat < s.toNat ∧ choose length wanted most longest = some ⟨0, 0, false⟩) ∨
       (s.toNat ≤ longest.toNat ∧ ∃ c, pieces length s = some c ∧
          choose length wanted most longest = some ⟨s, c, true⟩)) := by
    intro s hs e
    by_cases hl : s > longest
    · exact Or.inl ⟨UInt64.lt_iff_toNat_lt.mp hl, by rw [e, ite_eq_left hl]⟩
    · obtain ⟨c, hc, _⟩ := pieces_exact length s hs
      refine Or.inr ⟨Nat.le_of_not_lt fun x => hl (UInt64.lt_iff_toNat_lt.mpr x), c, hc, ?_⟩
      rw [e, ite_eq_right hl, hc]; rfl
  by_cases hlt : q < wanted
  · have hlt' := UInt64.lt_iff_toNat_lt.mp hlt
    refine ⟨wanted, Nat.le_refl _, ?_, fun d hd _ => hd, finish wanted hw ?_⟩
    · have := Nat.mul_le_mul_right most.toNat (Nat.le_of_lt hlt')
      rw [Nat.mul_comm most.toNat]; omega
    · by_cases hl : wanted > longest <;> simp [choose, hq, hlt, hl]
  · have hge : wanted.toNat ≤ q.toNat := Nat.le_of_not_lt fun x => hlt (UInt64.lt_iff_toNat_lt.mpr x)
    refine ⟨q, hge, by rw [Nat.mul_comm]; exact hup, ?_, finish q (by omega) ?_⟩
    · intro d _ hd; exact hleast d (by rw [Nat.mul_comm]; exact hd)
    · by_cases hl : q > longest <;> simp [choose, hq, hlt, hl]

/-- L1: a layout keeps every limit, its parts cover the upload, and none of them is empty. -/
theorem choose_sound (length wanted most longest : UInt64) (h : Asked length wanted most) (r : Layout)
    (hr : choose length wanted most longest = some r) (ok : r.ok = true) :
    wanted.toNat ≤ r.size.toNat ∧ r.size.toNat ≤ longest.toNat ∧
      1 ≤ r.count.toNat ∧ r.count.toNat ≤ most.toNat ∧
      (r.count.toNat - 1) * r.size.toNat < length.toNat ∧
      length.toNat ≤ r.count.toNat * r.size.toNat := by
  obtain ⟨s, h1, h2, _, ⟨_, e⟩ | ⟨h4, c, hc, e⟩⟩ := choose_eq length wanted most longest h
  · rw [e] at hr; cases Option.some.inj hr; cases ok
  · rw [e] at hr
    cases Option.some.inj hr
    obtain ⟨hl, hw, _⟩ := h
    obtain ⟨q, hq, hup, hleast⟩ := pieces_exact length s (by omega)
    cases Option.some.inj (hq.symm.trans hc)
    have hpos : 0 < c.toNat := by
      apply Nat.pos_of_ne_zero; intro z
      rw [z, Nat.zero_mul] at hup; omega
    refine ⟨h1, h4, hpos, hleast _ h2, ?_, hup⟩
    show (c.toNat - 1) * s.toNat < length.toNat
    apply Nat.lt_of_not_le; intro x
    have := hleast _ x
    omega

/-- L2: `choose` refuses exactly when no size would do, and it takes the smallest that does. -/
theorem choose_least (length wanted most longest : UInt64) (h : Asked length wanted most) :
    ∃ r, choose length wanted most longest = some r ∧
      (r.ok = true ↔ ∃ d : Nat, wanted.toNat ≤ d ∧ d ≤ longest.toNat ∧ length.toNat ≤ most.toNat * d) ∧
      (r.ok = true → ∀ d : Nat, wanted.toNat ≤ d → length.toNat ≤ most.toNat * d → r.size.toNat ≤ d) := by
  obtain ⟨s, h1, h2, h3, ⟨h4, e⟩ | ⟨h4, c, _, e⟩⟩ := choose_eq length wanted most longest h
  · refine ⟨_, e, ⟨fun x => (by cases x), ?_⟩, fun x => (by cases x)⟩
    rintro ⟨d, d1, d2, d3⟩
    have := h3 d d1 d3
    omega
  · exact ⟨_, e, ⟨fun _ => ⟨s.toNat, h1, h4, h2⟩, fun _ => rfl⟩, fun _ => h3⟩

/-- L3: `fits` is the product over the natural numbers, which it never forms. -/
theorem fits_exact (size count room : UInt64) (hc : 0 < count.toNat) :
    fits size count room = some (decide (count.toNat * size.toNat ≤ room.toNat)) := by
  have h0 : count ≠ 0 := by
    intro e; rw [e] at hc; simp at hc
  have : (size ≤ room / count) ↔ count.toNat * size.toNat ≤ room.toNat := by
    rw [UInt64.le_iff_toNat_le, UInt64.toNat_div, Nat.le_div_iff_mul_le hc, Nat.mul_comm]
  simp [fits, raven_div_u64, h0, this]

end Layout
