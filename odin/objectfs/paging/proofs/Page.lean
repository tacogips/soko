import Paging

/-! Theorems about the extracted `odin/objectfs/paging`. `p i` stands for "key number `i` is after
the cursor". Keys are strictly ascending, so `p` is monotone. -/
namespace Paging

/-- The loop of `page_bounds`: ask about the middle key until the interval is empty. -/
def locate (p : Nat → Bool) : Nat → Search → Search
  | 0, s => s
  | fuel + 1, s => if s.lo < s.hi then locate p fuel (search_step s (p (search_mid s).toNat)) else s

/-- The linear filter: the numbers of the keys after the cursor, in order. -/
def eligible (p : Nat → Bool) (n : Nat) : List Nat := (List.range n).filter p

theorem mid_toNat (s : Search) (h : s.lo.toNat ≤ s.hi.toNat) :
    (search_mid s).toNat = s.lo.toNat + (s.hi.toNat - s.lo.toNat) / 2 := by
  have hh := s.hi.toNat_lt
  have hs : (s.hi - s.lo).toNat = s.hi.toNat - s.lo.toNat := UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h)
  show (s.lo + (s.hi - s.lo) / 2).toNat = _
  rw [UInt64.toNat_add, UInt64.toNat_div, hs]
  have : (2 : UInt64).toNat = 2 := rfl
  rw [this]
  omega

/-- The key that is looked at always exists. -/
theorem mid_in_range (s : Search) (h : s.lo.toNat < s.hi.toNat) :
    s.lo.toNat ≤ (search_mid s).toNat ∧ (search_mid s).toNat < s.hi.toNat := by
  rw [mid_toNat s (Nat.le_of_lt h)]
  omega

theorem step_true (s : Search) : search_step s true = ⟨s.lo, search_mid s⟩ := rfl
theorem step_false (s : Search) : search_step s false = ⟨search_mid s + 1, s.hi⟩ := rfl

/-- What the interval means while the search runs. -/
def Bracket (p : Nat → Bool) (n : Nat) (s : Search) : Prop :=
  s.lo.toNat ≤ s.hi.toNat ∧ s.hi.toNat ≤ n ∧
  (∀ i, i < s.lo.toNat → p i = false) ∧ (∀ i, s.hi.toNat ≤ i → i < n → p i = true)

theorem step_bracket (p : Nat → Bool) (n : Nat) (mono : ∀ i j, i ≤ j → p i = true → p j = true)
    (s : Search) (b : Bracket p n s) (h : s.lo.toNat < s.hi.toNat) :
    Bracket p n (search_step s (p (search_mid s).toNat)) ∧
    (search_step s (p (search_mid s).toNat)).hi.toNat - (search_step s (p (search_mid s).toNat)).lo.toNat
      < s.hi.toNat - s.lo.toNat := by
  obtain ⟨_, b2, b3, b4⟩ := b
  have hm := mid_in_range s h
  cases hp : p (search_mid s).toNat with
  | true =>
    rw [step_true]
    exact ⟨⟨hm.1, by show (search_mid s).toNat ≤ n; omega, b3, fun i hi _ => mono _ i hi hp⟩,
      by show (search_mid s).toNat - s.lo.toNat < _; omega⟩
  | false =>
    rw [step_false]
    have hh := s.hi.toNat_lt
    have e : (search_mid s + 1).toNat = (search_mid s).toNat + 1 := by
      rw [UInt64.toNat_add]
      have : (1 : UInt64).toNat = 1 := rfl
      rw [this]
      omega
    refine ⟨⟨?_, b2, ?_, b4⟩, ?_⟩
    · show (search_mid s + 1).toNat ≤ s.hi.toNat
      omega
    · intro i hi
      have hi' : i < (search_mid s + 1).toNat := hi
      cases hq : p i with
      | false => rfl
      | true =>
        have := mono i (search_mid s).toNat (by omega) hq
        simp [hp] at this
    · show s.hi.toNat - (search_mid s + 1).toNat < _
      omega

theorem locate_bracket (p : Nat → Bool) (n : Nat) (mono : ∀ i j, i ≤ j → p i = true → p j = true) :
    ∀ (fuel : Nat) (s : Search), Bracket p n s → s.hi.toNat - s.lo.toNat ≤ fuel →
      Bracket p n (locate p fuel s) ∧ (locate p fuel s).lo = (locate p fuel s).hi := by
  intro fuel
  induction fuel with
  | zero =>
    intro s b hf
    refine ⟨b, ?_⟩
    have := b.1
    exact UInt64.toNat_inj.mp (by show s.lo.toNat = s.hi.toNat; omega)
  | succ k ih =>
    intro s b hf
    unfold locate
    by_cases h : s.lo < s.hi
    · rw [ite_eq_left h]
      have h' : s.lo.toNat < s.hi.toNat := UInt64.lt_iff_toNat_lt.mp h
      have st := step_bracket p n mono s b h'
      exact ih _ st.1 (by omega)
    · rw [ite_eq_right h]
      refine ⟨b, ?_⟩
      have h' : ¬ s.lo.toNat < s.hi.toNat := fun x => h (UInt64.lt_iff_toNat_lt.mpr x)
      have := b.1
      exact UInt64.toNat_inj.mp (by omega)

/-- A monotone predicate that turns true at `lo` selects exactly the numbers from `lo` on. -/
theorem eligible_eq (p : Nat → Bool) (n lo : Nat) (hle : lo ≤ n) (before : ∀ i, i < lo → p i = false)
    (from_lo : ∀ i, lo ≤ i → i < n → p i = true) : eligible p n = List.range' lo (n - lo) := by
  unfold eligible
  have e : List.range n = List.range' 0 lo ++ List.range' lo (n - lo) := by
    rw [List.range_eq_range']
    have := List.range'_append (s := 0) (m := lo) (n := n - lo) (step := 1)
    simp at this
    rw [this]
    congr 1
    omega
  rw [e, List.filter_append]
  have h1 : (List.range' 0 lo).filter p = [] := by
    rw [List.filter_eq_nil_iff]
    intro i hi
    have := List.mem_range'_1.mp hi
    simp [before i (by omega)]
  have h2 : (List.range' lo (n - lo)).filter p = List.range' lo (n - lo) := by
    rw [List.filter_eq_self]
    intro i hi
    have := List.mem_range'_1.mp hi
    exact from_lo i this.1 (by omega)
  simp [h1, h2]

/-- The page `page_bounds` returns for a nonempty cursor. -/
def page (p : Nat → Bool) (n limit : UInt64) : Window :=
  window (locate p n.toNat (search_begin n)).lo n limit

theorem take_range_le (s n k : Nat) (h : k ≤ n) : (List.range' s n).take k = List.range' s k := by
  have e := List.range'_append (s := s) (m := k) (n := n - k) (step := 1)
  have hn : k + (n - k) = n := by omega
  rw [hn] at e
  rw [← e]
  exact List.take_left' List.length_range'

theorem window_zero (lo n : UInt64) : window lo n 0 = ⟨0, 0, false⟩ := rfl

theorem window_pos (lo n limit : UInt64) (h : 0 < limit.toNat) :
    window lo n limit = if n - lo > limit then ⟨lo, lo + limit, true⟩ else ⟨lo, n, false⟩ := by
  have hz : limit ≠ 0 := by
    intro e
    rw [e] at h
    exact absurd h (by decide)
  unfold window
  by_cases hc : n - lo > limit <;> simp [Id.run, hz, hc] <;> rfl

/-- The search equals the linear filter: the page is the first `limit` keys after the cursor, and
`truncated` says exactly whether more of them remain. -/
theorem page_eq_filter (p : Nat → Bool) (mono : ∀ i j, i ≤ j → p i = true → p j = true)
    (n limit : UInt64) (hl : 0 < limit.toNat) :
    let w := page p n limit
    w.lo.toNat ≤ w.hi.toNat ∧ w.hi.toNat ≤ n.toNat ∧
    List.range' w.lo.toNat (w.hi.toNat - w.lo.toNat) = (eligible p n.toNat).take limit.toNat ∧
    (w.truncated = true ↔ limit.toNat < (eligible p n.toNat).length) := by
  have b0 : Bracket p n.toNat (search_begin n) :=
    ⟨Nat.zero_le _, Nat.le_refl _, fun i hi => absurd hi (Nat.not_lt_zero i), fun i h1 h2 => absurd h2 (Nat.not_lt.mpr h1)⟩
  have r := locate_bracket p n.toNat mono n.toNat (search_begin n) b0 (by show n.toNat - 0 ≤ _; omega)
  obtain ⟨⟨_, r2, r3, r4⟩, r5⟩ := r
  rw [← r5] at r2 r4
  have el := eligible_eq p n.toNat _ r2 r3 r4
  intro w
  have hw : w = page p n limit := rfl
  unfold page at hw
  generalize (locate p n.toNat (search_begin n)).lo = lo at *
  rw [window_pos _ _ _ hl] at hw
  have hs : (n - lo).toNat = n.toNat - lo.toNat := UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr r2)
  have hn := n.toNat_lt
  rw [el, List.length_range']
  by_cases hc : n - lo > limit
  · have hc' : limit.toNat < n.toNat - lo.toNat := by
      rw [← hs]
      exact UInt64.lt_iff_toNat_lt.mp hc
    have ha : (lo + limit).toNat = lo.toNat + limit.toNat := by
      rw [UInt64.toNat_add]
      omega
    rw [ite_eq_left hc] at hw
    rw [hw]
    refine ⟨?_, ?_, ?_, ?_⟩
    · show lo.toNat ≤ (lo + limit).toNat
      omega
    · show (lo + limit).toNat ≤ _
      omega
    · show List.range' lo.toNat ((lo + limit).toNat - lo.toNat) = _
      rw [ha, take_range_le _ _ _ (Nat.le_of_lt hc')]
      congr 1
      omega
    · simp [hc']
  · have hc' : ¬ limit.toNat < n.toNat - lo.toNat := by
      rw [← hs]
      exact fun x => hc (UInt64.lt_iff_toNat_lt.mpr x)
    rw [ite_eq_right hc] at hw
    rw [hw]
    refine ⟨r2, Nat.le_refl _, ?_, ?_⟩
    · show List.range' lo.toNat (n.toNat - lo.toNat) = _
      rw [List.take_of_length_le (by rw [List.length_range']; omega)]
    · simp
      omega

/-- L2: a truncated page holds at least one key, and its last key, the next cursor, is after the
old cursor. This does not depend on what happens to the objects afterwards. -/
theorem token_moves_forward (p : Nat → Bool) (mono : ∀ i j, i ≤ j → p i = true → p j = true)
    (n limit : UInt64) (hl : 0 < limit.toNat) (ht : (page p n limit).truncated = true) :
    (page p n limit).lo.toNat < (page p n limit).hi.toNat ∧
    p ((page p n limit).hi.toNat - 1) = true := by
  have h := page_eq_filter p mono n limit hl
  simp only at h
  obtain ⟨h1, _, h3, h4⟩ := h
  have hlen := h4.mp ht
  have hl2 := congrArg List.length h3
  rw [List.length_range', List.length_take] at hl2
  have hlt : (page p n limit).lo.toNat < (page p n limit).hi.toNat := by omega
  refine ⟨hlt, ?_⟩
  have hm : (page p n limit).hi.toNat - 1 ∈ (eligible p n.toNat).take limit.toNat := by
    rw [← h3]
    exact List.mem_range'_1.mpr (by omega)
  have := List.mem_of_mem_take hm
  exact (List.mem_filter.mp this).2

end Paging
