import Retry

/-! Theorems about the extracted `odin/s3/retry`: the functions that every retry loop of the
client calls, and that decides whether a download begins again. How a loop classifies an attempt,
sleeps and sends, and how a download sees that the object changed, is outside these theorems. -/
namespace Retry

/-- C4: the whole policy as one condition. -/
theorem again_exact (k : Kind) (s : UInt32) (c r : Bool) (left : UInt64) :
    again k s c r left = true ↔
      r = true ∧ left ≠ 0 ∧ (k = Kind.Transport ∨
        (k = Kind.Status ∧ s ≠ 412 ∧ ¬(300 ≤ s ∧ s ≤ 399) ∧
          (c = true ∨ transient_status s = true))) := by
  cases k <;> cases r <;> by_cases h : left = 0 <;> by_cases h1 : s = 412 <;>
    by_cases h2 : 300 ≤ s <;> by_cases h3 : s ≤ 399 <;>
    simp [again, Id.run, pure, h, h1, h2, h3]

/-- The statuses that end a call whatever the service says and whatever is left. -/
theorem final_statuses (s : UInt32) (c r : Bool) (left : UInt64)
    (h : s = 412 ∨ (300 ≤ s ∧ s ≤ 399)) : again Kind.Status s c r left = false := by
  cases hr : again Kind.Status s c r left with
  | false => rfl
  | true =>
    obtain ⟨_, _, hk | ⟨_, h1, h2, _⟩⟩ := (again_exact Kind.Status s c r left).mp hr
    · cases hk
    · rcases h with h | h
      · exact absurd h h1
      · exact absurd h h2

theorem wait_exact (u : UInt64) :
    ∃ w, wait_ms u = some w ∧ w.toNat = 50 * 2 ^ min u.toNat 6 := by
  by_cases h : u > 6
  · have hn : 6 < u.toNat := by simpa [UInt64.lt_iff_toNat_lt] using h
    refine ⟨3200, ?_, ?_⟩
    · have hs : raven_shl_u64 50 (UInt64.toNat 6 : Int) = some 3200 := by decide
      simp only [wait_ms, h, decide_true, ite_true]
      exact hs
    · rw [Nat.min_eq_right (by omega)]; rfl
  · have hn : u.toNat ≤ 6 := by
      have : ¬ 6 < u.toNat := by simpa [UInt64.lt_iff_toNat_lt] using h
      omega
    have hc : u = 0 ∨ u = 1 ∨ u = 2 ∨ u = 3 ∨ u = 4 ∨ u = 5 ∨ u = 6 := by
      simp only [← UInt64.toNat_inj]
      simp
      omega
    rcases hc with h | h | h | h | h | h | h <;> subst h <;>
      exact ⟨_, rfl, by decide⟩

theorem next_stop (b : Budget) (k : Kind) (s : UInt32) (c r : Bool)
    (h : again k s c r b.left = false) : next b k s c r = some (b, 0) := by
  simp [next, h]

/-- One repeat costs one unit and never faults. -/
theorem next_repeat (b : Budget) (k : Kind) (s : UInt32) (c r : Bool)
    (h : again k s c r b.left = true) :
    ∃ w, next b k s c r = some ({ left := b.left - 1, used := b.used + 1 }, w) ∧
      w.toNat = 50 * 2 ^ min b.used.toNat 6 := by
  obtain ⟨w, hw, hv⟩ := wait_exact b.used
  exact ⟨w, by simp [next, h, hw], hv⟩

/-- How one attempt failed. -/
structure Fail where
  kind : Kind
  status : UInt32
  code : Bool
  replayable : Bool

/-- The waits of a loop that sends again exactly when `next` gives a wait. -/
def waits : Budget → List Fail → List UInt64
  | _, [] => []
  | b, f :: l =>
    match next b f.kind f.status f.code f.replayable with
    | some (b', w) => if w = 0 then [] else w :: waits b' l
    | none => []

/-- C2: whatever fails, at most `left` repeats follow the first attempt, and repeat number
`i` (from 0) waits `50 * 2 ^ min (used + i) 6` ms. -/
theorem waits_bounded (l : List Fail) (b : Budget) (hb : b.used.toNat + b.left.toNat < 2 ^ 64) :
    (waits b l).length ≤ b.left.toNat ∧
      ∀ i (hi : i < (waits b l).length),
        ((waits b l)[i]).toNat = 50 * 2 ^ min (b.used.toNat + i) 6 := by
  induction l generalizing b with
  | nil => simp [waits]
  | cons f l ih =>
    cases h : again f.kind f.status f.code f.replayable b.left with
    | false => simp [waits, next_stop b _ _ _ _ h]
    | true =>
      obtain ⟨w, hn, hw⟩ := next_repeat b _ _ _ _ h
      have hl : b.left ≠ 0 := ((again_exact _ _ _ _ _).mp h).2.1
      have hl' : 0 < b.left.toNat := by
        rcases Nat.eq_zero_or_pos b.left.toNat with h0 | h0
        · exact absurd (UInt64.toNat_inj.mp (by simpa using h0)) hl
        · exact h0
      have hleft : (b.left - 1).toNat = b.left.toNat - 1 := by
        rw [UInt64.toNat_sub_of_le]
        · rfl
        · rw [UInt64.le_iff_toNat_le]; exact hl'
      have hused : (b.used + 1).toNat = b.used.toNat + 1 := by
        rw [UInt64.toNat_add]
        simp
        omega
      have hw0 : w ≠ 0 := by
        intro h0
        rw [h0] at hw
        have : 0 < 2 ^ min b.used.toNat 6 := Nat.pow_pos (by decide)
        have h1 : (0 : UInt64).toNat = 0 := rfl
        omega
      have hrest := ih { left := b.left - 1, used := b.used + 1 } (by simp only [hleft, hused]; omega)
      simp only [hleft, hused] at hrest
      have he : waits b (f :: l) = w :: waits { left := b.left - 1, used := b.used + 1 } l := by
        simp [waits, hn, hw0]
      rw [he]
      refine ⟨by simp only [List.length_cons]; omega, ?_⟩
      intro i hi
      cases i with
      | zero => simpa using hw
      | succ i =>
        have := hrest.2 i (by simpa using hi)
        simp only [List.getElem_cons_succ]
        rw [this]
        congr 3
        omega

/-- R2: a round is charged exactly when the object changed, its stage is gone and a restart is
left. A refusal changes nothing. -/
theorem restart_exact (b : Budget) (changed clean : Bool) :
    restart b changed clean =
      if changed = true ∧ clean = true ∧ b.left ≠ 0
      then ({ left := b.left - 1, used := b.used + 1 }, true) else (b, false) := by
  cases changed <;> cases clean <;> by_cases h : b.left = 0 <;>
    simp [restart, Id.run, pure, h]

/-- How one round of a download failed. -/
structure Round where
  changed : Bool
  clean : Bool

/-- The budget at the end of a call that begins again exactly when `restart` says so, and the
number of rounds that followed the first one. -/
def rounds : Budget → List Round → Budget × Nat
  | b, [] => (b, 0)
  | b, r :: l =>
    match restart b r.changed r.clean with
    | (b', true) => ((rounds b' l).1, (rounds b' l).2 + 1)
    | (b', false) => (b', 0)

/-- R2: whatever happens to the object, at most `left` rounds follow the first, `used` counts
them, no unit is lost, and each of them follows a round that ended with a change and cleanly. -/
theorem rounds_bounded (l : List Round) (b : Budget) (hb : b.used.toNat + b.left.toNat < 2 ^ 64) :
    (rounds b l).2 ≤ b.left.toNat ∧
      (rounds b l).1.used.toNat = b.used.toNat + (rounds b l).2 ∧
      (rounds b l).1.left.toNat + (rounds b l).2 = b.left.toNat ∧
      ∀ r ∈ l.take (rounds b l).2, r.changed = true ∧ r.clean = true := by
  induction l generalizing b with
  | nil => simp [rounds]
  | cons r l ih =>
    by_cases h : r.changed = true ∧ r.clean = true ∧ b.left ≠ 0
    · have hl : 0 < b.left.toNat := by
        rcases Nat.eq_zero_or_pos b.left.toNat with h0 | h0
        · exact absurd (UInt64.toNat_inj.mp (by simpa using h0)) h.2.2
        · exact h0
      have hleft : (b.left - 1).toNat = b.left.toNat - 1 := by
        rw [UInt64.toNat_sub_of_le]
        · rfl
        · rw [UInt64.le_iff_toNat_le]; exact hl
      have hused : (b.used + 1).toNat = b.used.toNat + 1 := by
        rw [UInt64.toNat_add]
        simp
        omega
      have hs : restart b r.changed r.clean = ({ left := b.left - 1, used := b.used + 1 }, true) := by
        rw [restart_exact, ite_eq_left h]
      have hr := ih { left := b.left - 1, used := b.used + 1 } (by simp only [hleft, hused]; omega)
      simp only [hleft, hused] at hr
      simp only [rounds, hs, List.take_succ_cons, List.mem_cons]
      refine ⟨by omega, by omega, by omega, ?_⟩
      rintro x (hx | hx)
      · subst hx; exact ⟨h.1, h.2.1⟩
      · exact hr.2.2.2 x hx
    · have hs : restart b r.changed r.clean = (b, false) := by
        rw [restart_exact, ite_eq_right h]
      simp [rounds, hs]

/-- A final list of rounds that all changed uses the whole budget: the bound is reached. -/
theorem rounds_reach (n : Nat) (b : Budget) (hb : b.used.toNat + b.left.toNat < 2 ^ 64)
    (hn : b.left.toNat ≤ n) :
    (rounds b (List.replicate n ⟨true, true⟩)).2 = b.left.toNat := by
  induction n generalizing b with
  | zero => simp [rounds]; omega
  | succ n ih =>
    by_cases h : b.left = 0
    · simp [List.replicate_succ, rounds, restart_exact, h]
    · have hl : 0 < b.left.toNat := by
        rcases Nat.eq_zero_or_pos b.left.toNat with h0 | h0
        · exact absurd (UInt64.toNat_inj.mp (by simpa using h0)) h
        · exact h0
      have hleft : (b.left - 1).toNat = b.left.toNat - 1 := by
        rw [UInt64.toNat_sub_of_le]
        · rfl
        · rw [UInt64.le_iff_toNat_le]; exact hl
      have hused : (b.used + 1).toNat = b.used.toNat + 1 := by
        rw [UInt64.toNat_add]
        simp
        omega
      have hr := ih { left := b.left - 1, used := b.used + 1 }
        (by simp only [hleft, hused]; omega) (by simp only [hleft]; omega)
      simp only [hleft] at hr
      simp [List.replicate_succ, rounds, restart_exact, h, hr]
      omega

end Retry
