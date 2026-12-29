import Calendar

/-! Theorems about the extracted `odin/calendar`: the calendar rule, the shape of an era, and the
code. Text, clocks and seconds are outside.

Raven's audit pays for every use of a constant in every declaration, and each call of `omega` is a
declaration of its own. So the file is one module, bounds are proved together, and the twelve months
are a table that the kernel computes. -/
namespace Calendar

/-! ## The calendar rule -/

def Leap (y : Int) : Prop := (y % 4 = 0 ∧ y % 100 ≠ 0) ∨ y % 400 = 0
instance (y : Int) : Decidable (Leap y) := inferInstanceAs (Decidable (_ ∨ _))
/-- The length of a month in a leap year. -/
def longest (m : Int) : Int := if m = 2 then 29 else if m = 4 ∨ m = 6 ∨ m = 9 ∨ m = 11 then 30 else 31
def monthLength (y m : Int) : Int := if m = 2 ∧ ¬ Leap y then 28 else longest m
def Real (y m d : Int) : Prop := 1 ≤ m ∧ m ≤ 12 ∧ 1 ≤ d ∧ d ≤ monthLength y m
/-- The day after y-m-d. -/
def next (y m d : Int) : Int × Int × Int :=
  if d < monthLength y m then (y, m, d + 1) else if m < 12 then (y, m + 1, 1) else (y + 1, 1, 1)

/-! ## Day numbers. Years begin on 1 March -/

/-- Days before 1 March of year p, and before month m after March. -/
def yearDays (p : Int) : Int := 365 * p + p / 4 - p / 100 + p / 400
def start (m : Int) : Int := (153 * m + 2) / 5
def dayNumber (y m d : Int) : Int :=
  yearDays (if m ≤ 2 then y - 1 else y) + start ((m + 9) % 12) + d - 719469

/-- The month after March, the month and the day of day k of a year. -/
def part (k : Int) : Int := (5 * k + 2) / 153
def named (q : Int) : Int := if q < 10 then q + 3 else q - 9
def monthOf (k : Int) : Int := named (part k)
def dayOf (k : Int) : Int := k - start (part k) + 1

/-- What the table says about month q after March: its name, its first day, and its length, which
fits between this month's days and the next one's. -/
def Row (q : Int) : Prop := (1 ≤ named q ∧ named q ≤ 12 ∧ (named q + 9) % 12 = q) ∧
  (0 ≤ start q ∧ start q < 400 ∧ 5 * start q ≤ 153 * q + 2 ∧ 153 * q ≤ 5 * start q + 2) ∧
  5 * (start q + longest (named q)) ≤ 153 * q + 155 ∧ start q + longest (named q) ≤ 366 ∧
  (153 * q + 153 ≤ 5 * (start q + longest (named q)) + 2 ∨ start q + longest (named q) = 366) ∧
  (named q = 2 ↔ start q + longest (named q) = 366) ∧ (named q = 2 → longest (named q) = 29)
def NextFacts (m : Int) : Prop := named ((m + 9) % 12) = m ∧ (m ≠ 2 → m ≠ 12 →
  start ((m + 1 + 9) % 12) = start ((m + 9) % 12) + longest m ∧ (m + 1 ≤ 2 ↔ m ≤ 2))
instance (q : Int) : Decidable (Row q) := by unfold Row; infer_instance
instance (m : Int) : Decidable (NextFacts m) := by unfold NextFacts; infer_instance
theorem month_table : ∀ q : Nat, q < 12 → Row q := by decide +kernel
theorem next_table : ∀ m : Nat, m < 13 → 1 ≤ (m : Int) → NextFacts m := by decide +kernel

/-- Day k of a year, and day d of month m. -/
def MonthFacts (k : Int) : Prop :=
  0 ≤ part k ∧ part k < 12 ∧ 0 ≤ start (part k) ∧ start (part k) < 400 ∧
  1 ≤ monthOf k ∧ monthOf k ≤ 12 ∧ 1 ≤ dayOf k ∧ dayOf k ≤ longest (monthOf k) ∧
  (monthOf k = 2 → dayOf k = 29 → k = 365) ∧ (monthOf k + 9) % 12 = part k
def DayFacts (m d k : Int) : Prop :=
  0 ≤ k ∧ k ≤ 365 ∧ monthOf k = m ∧ dayOf k = d ∧ (k = 365 → m = 2 ∧ d = 29)

theorem longest_bounds (m : Int) : 28 ≤ longest m ∧ longest m ≤ 31 := by
  unfold longest; split <;> try split
  all_goals decide
theorem monthLength_bounds (y m : Int) : 28 ≤ monthLength y m ∧ monthLength y m ≤ longest m := by
  unfold monthLength; split
  · rename_i c; rw [c.1]; decide
  · exact ⟨(longest_bounds m).1, Int.le_refl _⟩

/-- A quotient from its two bounds. -/
theorem div_at {n c q : Int} (hc : 0 < c) (h : c * q ≤ n ∧ n < c * q + c) : n / c = q := by
  refine Int.le_antisymm (Int.le_of_lt_add_one (Int.ediv_lt_of_lt_mul hc ?_)) (Int.le_ediv_of_mul_le hc ?_)
  · rw [Int.add_mul, Int.one_mul, Int.mul_comm q c]; exact h.2
  · rw [Int.mul_comm]; exact h.1

theorem month_facts {k : Int} (h : 0 ≤ k ∧ k < 366) : MonthFacts k := by
  have b : 0 ≤ part k ∧ part k < 12 ∧ 153 * part k ≤ 5 * k + 2 ∧ 5 * k + 2 < 153 * part k + 153 := by
    unfold part; omega
  unfold MonthFacts monthOf dayOf
  generalize part k = q at b ⊢
  obtain ⟨n, rfl⟩ := Int.eq_ofNat_of_zero_le b.1
  obtain ⟨⟨r1, r2, r3⟩, ⟨r4, r5, r6, r7⟩, r8, r9, r10, r11, r12⟩ := month_table n (Int.ofNat_lt.mp b.2.1)
  refine ⟨b.1, b.2.1, r4, r5, r1, r2, ?_⟩
  rw [and_assoc.symm, and_assoc.symm]
  refine ⟨?_, r3⟩
  generalize named n = m at r8 r9 r10 r11 r12 ⊢
  generalize longest m = l at r8 r9 r10 r11 r12 ⊢
  generalize start n = f at r4 r5 r6 r7 r8 r9 r10 r11 ⊢
  omega

theorem day_facts {m d : Int} (h : 1 ≤ m ∧ m ≤ 12 ∧ 1 ≤ d ∧ d ≤ longest m) :
    DayFacts m d (start ((m + 9) % 12) + d - 1) := by
  have b : 0 ≤ (m + 9) % 12 ∧ (m + 9) % 12 < 12 := by omega
  obtain ⟨i, rfl⟩ := Int.eq_ofNat_of_zero_le (Int.le_trans (by decide) h.1)
  have t := (next_table i (Int.ofNat_lt.mp (Int.lt_add_one_of_le h.2.1)) h.1).1
  generalize ((i : Int) + 9) % 12 = q at b t ⊢
  obtain ⟨n, rfl⟩ := Int.eq_ofNat_of_zero_le b.1
  obtain ⟨_, ⟨r4, _, _, r7⟩, r8, r9, _, r11, r12⟩ := month_table n (Int.ofNat_lt.mp b.2)
  rw [t] at r8 r9 r11 r12
  unfold DayFacts monthOf dayOf
  have e : part (start n + d - 1) = n ∧ 0 ≤ start n + d - 1 ∧ start n + d - 1 ≤ 365 ∧
      start n + d - 1 - start n + 1 = d ∧ (start n + d - 1 = 365 → (i : Int) = 2 ∧ d = 29) := by
    refine ⟨div_at (by decide) ?_, ?_⟩ <;> omega
  rw [e.1]; exact ⟨e.2.1, e.2.2.1, t, e.2.2.2⟩

/-- The year from 1 March has 366 days if its last day is a leap day. -/
theorem leap_days (p : Int) : yearDays (p + 1) = yearDays p + (if Leap (p + 1) then 366 else 365) := by
  unfold yearDays Leap; omega

theorem next_real {y m d : Int} (h : Real y m d) : Real (next y m d).1 (next y m d).2.1 (next y m d).2.2 := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  have p1 := monthLength_bounds y (m + 1)
  have p2 := monthLength_bounds (y + 1) 1
  unfold next Real
  by_cases c : d < monthLength y m
  · rw [ite_eq_left c]; exact ⟨h1, h2, Int.le_add_one h3, c⟩
  · rw [ite_eq_right c]
    by_cases c' : m < 12
    · rw [ite_eq_left c']; exact ⟨Int.le_add_one h1, c', Int.le_refl 1, Int.le_trans (show (1 : Int) ≤ 28 by decide) p1.1⟩
    · rw [ite_eq_right c']; exact ⟨Int.le_refl 1, show (1 : Int) ≤ 12 by decide, Int.le_refl 1, Int.le_trans (show (1 : Int) ≤ 28 by decide) p2.1⟩

/-- D1: the day number grows by one each day. -/
theorem next_number {y m d : Int} (h : Real y m d) :
    dayNumber (next y m d).1 (next y m d).2.1 (next y m d).2.2 = dayNumber y m d + 1 := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  unfold next
  by_cases c : d < monthLength y m
  · rw [ite_eq_left c]; unfold dayNumber; dsimp only; omega
  rw [ite_eq_right c, Int.le_antisymm h4 (Int.not_lt.mp c)]
  by_cases c12 : m = 12
  · subst c12
    show yearDays (y + 1 - 1) + 306 + 1 - 719469 = yearDays y + 275 + 31 - 719469 + 1
    rw [Int.add_sub_cancel]; omega
  rw [ite_eq_left (Int.lt_iff_le_and_ne.mpr ⟨h2, c12⟩)]
  by_cases c2 : m = 2
  · subst c2
    have l := leap_days (y - 1)
    rw [Int.sub_add_cancel] at l
    show yearDays y + 0 + 1 - 719469 = yearDays (y - 1) + 337 + monthLength y 2 - 719469 + 1
    have e : monthLength y 2 = if Leap y then 29 else 28 := by
      unfold monthLength; by_cases ly : Leap y <;> simp [ly, longest]
    rw [e, l]; split <;> omega
  · obtain ⟨n, rfl⟩ := Int.eq_ofNat_of_zero_le (Int.le_trans (by decide) h1)
    obtain ⟨t1, t2⟩ := (next_table n (Int.ofNat_lt.mp (Int.lt_add_one_of_le h2)) h1).2 c2 c12
    have e : monthLength y n = longest n := by unfold monthLength; rw [ite_eq_right (fun x => c2 x.1)]
    unfold dayNumber; dsimp only; rw [e, t1]; simp only [t2]; omega
theorem epoch : dayNumber 1970 1 1 = 0 := by decide

/-! ## An era of 400 years: centuries, cycles of 4 years, years, and days from 1 March -/

def Cut (a b e k : Int) : Prop := (0 ≤ a ∧ a < 4 ∧ 0 ≤ b ∧ b < 25 ∧ 0 ≤ e ∧ e < 4) ∧ 0 ≤ k ∧
  (k < 365 ∨ (k = 365 ∧ e = 3 ∧ (b < 24 ∨ a = 3)))
def eraDay (a b e k : Int) : Int := 36524 * a + 1461 * b + 365 * e + k
def eraYear (a b e : Int) : Int := 100 * a + 4 * b + e
def yearOf (E a b e k : Int) : Int := E * 400 + eraYear a b e + (if monthOf k ≤ 2 then 1 else 0)
/-- Days before year r of an era. -/
def yearStart (r : Int) : Int := r * 365 + r / 4 - r / 100

theorem cut_exists (n : Int) : ∃ E a b e k, Cut a b e k ∧ n = E * 146097 + eraDay a b e k := by
  obtain ⟨E, r, h1⟩ : ∃ E r, 0 ≤ r ∧ r < 146097 ∧ n = E * 146097 + r := ⟨n / 146097, n % 146097, by omega⟩
  obtain ⟨a, s, h2⟩ : ∃ a s, 0 ≤ a ∧ a < 4 ∧ 0 ≤ s ∧ r = 36524 * a + s ∧ (s < 36524 ∨ (s = 36524 ∧ a = 3)) := by
    by_cases c : r = 146096
    · exact ⟨3, 36524, by omega⟩
    · exact ⟨r / 36524, r % 36524, by omega⟩
  unfold Cut eraDay
  by_cases c : s % 1461 = 1460
  · exact ⟨E, a, s / 1461, 3, 365, by omega⟩
  · exact ⟨E, a, s / 1461, s % 1461 / 365, s % 1461 % 365, by omega⟩

theorem cut_bounds {a b e k : Int} (h : Cut a b e k) : (0 ≤ eraDay a b e k ∧ eraDay a b e k < 146097) ∧
    (0 ≤ eraYear a b e ∧ eraYear a b e < 400) ∧ 0 ≤ k ∧ k < 366 := by
  unfold Cut at h; unfold eraDay eraYear; omega

theorem year_start_cut {a b e k : Int} (h : Cut a b e k) : yearStart (eraYear a b e) = eraDay a b e 0 := by
  obtain ⟨h, _⟩ := h
  have q : (4 * (25 * a + b) ≤ eraYear a b e ∧ eraYear a b e < 4 * (25 * a + b) + 4) ∧
      100 * a ≤ eraYear a b e ∧ eraYear a b e < 100 * a + 100 := by unfold eraYear; omega
  unfold yearStart eraDay
  rw [div_at (by decide) q.1, div_at (by decide) q.2]; unfold eraYear; omega

theorem year_split (y : Int) : yearDays y = y / 400 * 146097 + yearStart (y - y / 400 * 400) := by
  have q : y / 4 = 100 * (y / 400) + (y - y / 400 * 400) / 4 ∧
      y / 100 = 4 * (y / 400) + (y - y / 400 * 400) / 100 := by omega
  unfold yearDays yearStart; rw [q.1, q.2]; omega

theorem cut_number {E a b e k : Int} (h : Cut a b e k) :
    dayNumber (yearOf E a b e k) (monthOf k) (dayOf k) = E * 146097 + eraDay a b e k - 719468 := by
  obtain ⟨_, hy, hk⟩ := cut_bounds h
  have hs := year_start_cut h
  have hp : (if monthOf k ≤ 2 then yearOf E a b e k - 1 else yearOf E a b e k) = E * 400 + eraYear a b e := by
    unfold yearOf; split
    · exact Int.add_sub_cancel _ _
    · exact Int.add_zero _
  have hE : (E * 400 + eraYear a b e) / 400 = E := div_at (by decide) (by omega)
  have hr : E * 400 + eraYear a b e - E * 400 = eraYear a b e := by rw [Int.add_comm, Int.add_sub_cancel]
  have t := (month_facts hk).2.2.2.2.2.2.2.2.2
  unfold dayNumber
  rw [hp, t, year_split, hE, hr, hs]; unfold eraDay dayOf; omega

theorem cut_real {E a b e k : Int} (h : Cut a b e k) : Real (yearOf E a b e k) (monthOf k) (dayOf k) := by
  obtain ⟨_, _, _, _, t1, t2, t3, t4, t5, _⟩ := month_facts (cut_bounds h).2.2
  refine ⟨t1, t2, t3, ?_⟩
  unfold monthLength; split
  · rename_i c
    rw [c.1, show longest 2 = 29 from rfl] at t4
    refine Int.le_of_lt_add_one (Int.lt_iff_le_and_ne.mpr ⟨t4, fun d => c.2 ?_⟩)
    have hk := t5 c.1 d
    have h2 : monthOf k ≤ 2 := by rw [c.1]; decide
    unfold yearOf Leap eraYear; rw [ite_eq_left h2]; unfold Cut at h; omega
  · exact t4

/-- Every real date is the date of a cut. -/
theorem real_cut {y m d : Int} (h : Real y m d) :
    ∃ E a b e k, Cut a b e k ∧ yearOf E a b e k = y ∧ monthOf k = m ∧ dayOf k = d := by
  obtain ⟨m1, m12, d1, hd⟩ := h
  have hd' := Int.le_trans hd (monthLength_bounds y m).2
  have hl : m = 2 ∧ d = 29 → Leap y := by
    intro ⟨e1, e2⟩; subst e1; subst e2
    by_cases c : Leap y
    · exact c
    · unfold monthLength at hd; rw [ite_eq_left ⟨rfl, c⟩] at hd; exact absurd hd (by decide)
  obtain ⟨k0, k1, km, kd, kl⟩ := day_facts ⟨m1, m12, d1, hd'⟩
  generalize start ((m + 9) % 12) + d - 1 = k at k0 k1 km kd kl
  have hp : ∀ p : Int, ∃ E a b e, (0 ≤ a ∧ a < 4 ∧ 0 ≤ b ∧ b < 25 ∧ 0 ≤ e ∧ e < 4) ∧
      E * 400 + eraYear a b e = p ∧ (Leap (p + 1) → e = 3 ∧ (b < 24 ∨ a = 3)) := fun p =>
    ⟨p / 400, p % 400 / 100, p % 100 / 4, p % 4, by unfold eraYear Leap; omega⟩
  obtain ⟨E, a, b, e, h1, h2, h3⟩ := hp (if m ≤ 2 then y - 1 else y)
  refine ⟨E, a, b, e, k, ⟨h1, k0, ?_⟩, ?_, km, kd⟩
  · rcases Int.lt_or_eq_of_le k1 with c | c
    · exact Or.inl c
    · have q := kl c
      rw [ite_eq_left (by rw [q.1]; decide), Int.sub_add_cancel] at h3
      exact Or.inr ⟨c, h3 (hl q)⟩
  · unfold yearOf; rw [km, h2]; split
    · exact Int.sub_add_cancel _ _
    · exact Int.add_zero _

/-- The code's formula finds the year of a day of an era. -/
theorem year_found {a b e k : Int} (h : Cut a b e k) : let n := eraDay a b e k
    (n - n / 1460 + n / 36524 - n / 146096) / 365 = eraYear a b e := by
  intro n
  have hn : n = eraDay a b e k := rfl
  clear_value n
  unfold Cut at h; unfold eraDay at hn
  -- The last day of an era is one century too many in both quotients.
  have hc : n / 36524 - n / 146096 = a := by
    by_cases last : n = 146096
    · rw [last]; show (1 : Int) + 3 - 1 = a; omega
    · have q : (36524 * a ≤ n ∧ n < 36524 * a + 36524) ∧ 146096 * 0 ≤ n ∧ n < 146096 * 0 + 146096 := by omega
      rw [div_at (by decide) q.1, div_at (by decide) q.2]; exact Int.sub_zero a
  have q := Int.mul_ediv_add_emod n 1460
  have q0 := Int.emod_nonneg n (show (1460 : Int) ≠ 0 by decide)
  have q1 := Int.emod_lt_of_pos n (show (0 : Int) < 1460 by decide)
  generalize n / 1460 = c at q ⊢
  generalize n % 1460 = r at q q0 q1
  generalize n / 36524 = u at hc ⊢
  generalize n / 146096 = v at hc ⊢
  exact div_at (by decide) (by unfold eraYear; omega)

/-! ## The code: each step without a wrap -/

def Fits (i : Int) : Prop := -9223372036854775808 ≤ i ∧ i < 9223372036854775808

theorem wrap {i : Int} (h : Fits i) : i.bmod (2 ^ 64) = i := Int.bmod_eq_of_le h.1 h.2
theorem of_int {i : Int} (h : Fits i) : (raven_ofint_i64 i).toInt = i := by
  unfold raven_ofint_i64; rw [Int64.toInt_ofInt]; exact wrap h
theorem add_at {a b : Int64} {i j : Int} (ha : a.toInt = i) (hb : b.toInt = j) (h : Fits (i + j)) :
    (a + b).toInt = i + j := by rw [Int64.toInt_add, ha, hb]; exact wrap h
theorem sub_at {a b : Int64} {i j : Int} (ha : a.toInt = i) (hb : b.toInt = j) (h : Fits (i - j)) :
    (a - b).toInt = i - j := by rw [Int64.toInt_sub, ha, hb]; exact wrap h
theorem mul_at {a b : Int64} {i j : Int} (ha : a.toInt = i) (hb : b.toInt = j) (h : Fits (i * j)) :
    (a * b).toInt = i * j := by rw [Int64.toInt_mul, ha, hb]; exact wrap h
theorem quot_at {a : Int64} {i n : Int} (ha : a.toInt = i) (h : 0 ≤ i) (hn : 0 < n) :
    (raven_ofint_i64 (Int.tdiv a.toInt n)).toInt = i / n := by
  rw [ha, Int.tdiv_eq_ediv_of_nonneg h]
  exact of_int ⟨Int.le_trans (by decide) (Int.ediv_nonneg h (Int.le_of_lt hn)),
    Int.lt_of_le_of_lt (Int.ediv_le_self n h) (ha ▸ Int64.toInt_lt a)⟩

/-- Rounding down, also below zero, with w one less than the divisor. -/
theorem floor_at {y w : Int64} {c : Int} (hc : 0 < c) (hw : w.toInt = c - 1) (h1 : Fits (y.toInt - (c - 1)))
    (h2 : Fits (y.toInt / c)) : (if y < 0 then raven_ofint_i64 (Int.tdiv (y - w).toInt c)
      else raven_ofint_i64 (Int.tdiv y.toInt c)).toInt = y.toInt / c := by
  by_cases h0 : y < 0
  · have n : y.toInt < 0 := Int64.lt_iff_toInt_lt.mp h0
    rw [ite_eq_left h0, sub_at rfl hw h1]
    generalize y.toInt = i at n h2 ⊢
    have e := Int.mul_ediv_add_emod (c - 1 - i) c
    have e0 := Int.emod_nonneg (c - 1 - i) (Int.ne_of_gt hc)
    have e1 := Int.emod_lt_of_pos (c - 1 - i) hc
    have q : i / c = -((c - 1 - i) / c) := div_at hc (by rw [Int.mul_neg]; omega)
    rw [← Int.neg_sub, Int.neg_tdiv, Int.tdiv_eq_ediv_of_nonneg (by omega), ← q]
    exact of_int h2
  · rw [ite_eq_right h0, Int.tdiv_eq_ediv_of_nonneg (Int.not_lt.mp fun x => h0 (Int64.lt_iff_toInt_lt.mpr x))]
    exact of_int h2

theorem era_of_year_exact {y : Int64} (h : -2 ^ 42 ≤ y.toInt ∧ y.toInt ≤ 2 ^ 42) :
    (era_of_year y).toInt = y.toInt / 400 := by
  have r : Fits (y.toInt - (400 - 1)) ∧ Fits (y.toInt / 400) := by unfold Fits; omega
  rw [← floor_at (w := 399) (by decide) rfl r.1 r.2]
  unfold era_of_year; by_cases c : y < 0 <;> simp only [Id.run, pure, c, decide_true, decide_false, Bool.false_eq_true, ite_true, ite_false]

theorem era_of_day_exact {z : Int64} (h : -2 ^ 60 ≤ z.toInt ∧ z.toInt ≤ 2 ^ 60) :
    (era_of_day z).toInt = z.toInt / 146097 := by
  have r : Fits (z.toInt - (146097 - 1)) ∧ Fits (z.toInt / 146097) := by unfold Fits; omega
  rw [← floor_at (w := 146096) (by decide) rfl r.1 r.2]
  unfold era_of_day; by_cases c : z < 0 <;> simp only [Id.run, pure, c, decide_true, decide_false, Bool.false_eq_true, ite_true, ite_false]

theorem year_start_at {y : Int64} {Y : Int} (h : y.toInt = Y) (b : 0 ≤ Y ∧ Y < 400) :
    (year_start y).toInt = yearStart Y := by
  have r : Fits (Y * 365) ∧ Fits (Y * 365 + Y / 4) ∧ Fits (Y * 365 + Y / 4 - Y / 100) := by unfold Fits; omega
  exact sub_at (add_at (mul_at (b := 365) (j := 365) h rfl r.1) (quot_at h b.1 (by decide)) r.2.1) (quot_at h b.1 (by decide)) r.2.2

theorem month_start_at {m : Int64} {M : Int} (h : m.toInt = M) (b : 0 ≤ M ∧ M < 12) :
    (month_start m).toInt = start M := by
  have r : Fits (153 * M) ∧ Fits (153 * M + 2) ∧ 0 ≤ 153 * M + 2 := by unfold Fits; omega
  exact quot_at (add_at (b := 2) (j := 2) (mul_at (a := 153) (i := 153) rfl h r.1) rfl r.2.1) r.2.2 (by decide)

theorem month_of_at {k : Int64} {K : Int} (h : k.toInt = K) (b : 0 ≤ K ∧ K < 366) : (month_of k).toInt = part K := by
  have r : Fits (5 * K) ∧ Fits (5 * K + 2) ∧ 0 ≤ 5 * K + 2 := by unfold Fits; omega
  exact quot_at (add_at (b := 2) (j := 2) (mul_at (a := 5) (i := 5) rfl h r.1) rfl r.2.1) r.2.2 (by decide)

theorem year_of_at {n : Int64} {N : Int} (h : n.toInt = N) (b : 0 ≤ N ∧ N < 146097) :
    (year_of n).toInt = (N - N / 1460 + N / 36524 - N / 146096) / 365 := by
  have r : Fits (N - N / 1460) ∧ Fits (N - N / 1460 + N / 36524) ∧
      Fits (N - N / 1460 + N / 36524 - N / 146096) ∧ 0 ≤ N - N / 1460 + N / 36524 - N / 146096 := by unfold Fits; omega
  have q : ∀ c : Int, 0 < c → (raven_ofint_i64 (Int.tdiv n.toInt c)).toInt = N / c := fun c => quot_at h b.1
  exact quot_at (sub_at (add_at (sub_at h (q 1460 (by decide)) r.1) (q 36524 (by decide)) r.2.1)
    (q 146096 (by decide)) r.2.2.1) r.2.2.2 (by decide)

/-- D2: the weekday, and day 0 is a Thursday. -/
theorem weekday_exact (d : Int64) (h : -2 ^ 60 ≤ d.toInt ∧ d.toInt ≤ 2 ^ 60) :
    (weekday d).toInt = (d.toInt + 4) % 7 := by
  have e := Int.mul_tdiv_add_tmod (d.toInt + 4) 7
  have e0 := Int.lt_tmod_of_pos (d.toInt + 4) (show (0 : Int) < 7 by decide)
  have e1 := Int.tmod_lt_of_pos (d.toInt + 4) (show (0 : Int) < 7 by decide)
  have r : Fits (d.toInt + 4) ∧ Fits (Int.tmod (d.toInt + 4) 7) ∧ Fits (Int.tmod (d.toInt + 4) 7 + 7) := by unfold Fits; omega
  have w : (raven_ofint_i64 (Int.tmod (d + 4).toInt 7)).toInt = Int.tmod (d.toInt + 4) 7 := by
    rw [add_at (b := 4) (j := 4) rfl rfl r.1]; exact of_int r.2.1
  unfold weekday
  generalize raven_ofint_i64 (Int.tmod (d + 4).toInt 7) = x at w ⊢
  by_cases c : x < 0
  · have c' : x.toInt < 0 := Int64.lt_iff_toInt_lt.mp c
    simp only [Id.run, pure, c, decide_true, ite_true]
    rw [w] at c'
    rw [add_at (b := 7) (j := 7) w rfl r.2.2]; omega
  · have c' : ¬ x.toInt < 0 := fun y => c (Int64.lt_iff_toInt_lt.mpr y)
    simp only [Id.run, pure, c, decide_false, Bool.false_eq_true, ite_false]
    rw [w] at c' ⊢; omega

theorem is_leap_exact (y : Int64) : is_leap y = true ↔ Leap y.toInt := by
  have z : ∀ n : Int, 0 < n → n < 1000 → (raven_ofint_i64 (Int.tmod y.toInt n) = 0 ↔ y.toInt % n = 0) := by
    intro n h1 h2
    have h3 := Int.tmod_lt_of_pos y.toInt h1
    have h4 := Int.lt_tmod_of_pos y.toInt h1
    rw [← Int64.toInt_inj, of_int (by unfold Fits; omega)]
    show Int.tmod y.toInt n = 0 ↔ _
    rw [← Int.dvd_iff_tmod_eq_zero, Int.dvd_iff_emod_eq_zero]
  simp only [is_leap, Id.run, pure, Leap, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, ne_eq,
    z 4 (by decide) (by decide), z 100 (by decide) (by decide), z 400 (by decide) (by decide)]

theorem days_in_month_exact (y m : Int64) : (days_in_month y m).toInt = monthLength y.toInt m.toInt := by
  have e : ∀ n : Int64, (m.toInt = n.toInt ↔ m = n) := fun n => Int64.toInt_inj
  have e2 : m.toInt = 2 ↔ m = 2 := e 2
  have e4 : m.toInt = 4 ↔ m = 4 := e 4
  have e6 : m.toInt = 6 ↔ m = 6 := e 6
  have e9 : m.toInt = 9 ↔ m = 9 := e 9
  have e11 : m.toInt = 11 ↔ m = 11 := e 11
  simp only [monthLength, longest, e2, e4, e6, e9, e11, ← is_leap_exact]
  by_cases h2 : m = 2
  · by_cases hl : is_leap y = true <;> simp [days_in_month, Id.run, pure, h2, hl]
  · by_cases h : m = 4 ∨ m = 6 ∨ m = 9 ∨ m = 11
    · rcases h with h | h | h | h <;> simp [days_in_month, Id.run, pure, h]
    · simp only [not_or] at h; simp [days_in_month, Id.run, pure, h2, h]

/-! ## The code: whole conversions -/

theorem days_key {y m d : Int64} {Y M D : Int} (hy : y.toInt = Y) (hm : m.toInt = M) (hd : d.toInt = D)
    (bY : -2 ^ 41 ≤ Y ∧ Y ≤ 2 ^ 41) (bM : 1 ≤ M ∧ M ≤ 12) (bD : 1 ≤ D ∧ D ≤ 31) :
    (era_of_year y * 146097 + (year_start (y - era_of_year y * 400) +
      month_start (raven_ofint_i64 (Int.tmod (m + 9).toInt 12)) + (d - 1)) - 719468).toInt =
    yearDays Y + start ((M + 9) % 12) + D - 719469 := by
  have he : (era_of_year y).toInt = Y / 400 := by rw [era_of_year_exact (by omega), hy]
  have r1 : (Fits (Y / 400 * 400) ∧ Fits (Y - Y / 400 * 400) ∧ Fits (Y / 400 * 146097)) ∧ Fits (M + 9) ∧
      0 ≤ M + 9 ∧ Fits ((M + 9) % 12) ∧ Fits (D - 1) := by unfold Fits; omega
  have bR : (0 ≤ Y - Y / 400 * 400 ∧ Y - Y / 400 * 400 < 400) ∧ 0 ≤ (M + 9) % 12 ∧ (M + 9) % 12 < 12 := by omega
  have hr := sub_at hy (mul_at (b := 400) (j := 400) he rfl r1.1.1) r1.1.2.1
  have hs := year_start_at hr bR.1
  have ht : (raven_ofint_i64 (Int.tmod (m + 9).toInt 12)).toInt = (M + 9) % 12 := by
    rw [add_at (b := 9) (j := 9) hm rfl r1.2.1, Int.tmod_eq_emod_of_nonneg r1.2.2.1]; exact of_int r1.2.2.2.1
  have hq := month_start_at ht bR.2
  have s := year_split Y
  have b1 : 0 ≤ yearStart (Y - Y / 400 * 400) ∧ yearStart (Y - Y / 400 * 400) < 146097 := by
    unfold yearStart; generalize Y - Y / 400 * 400 = r at bR; clear bY bM bD r1 s; omega
  have b2 : 0 ≤ start ((M + 9) % 12) ∧ start ((M + 9) % 12) < 400 := by
    unfold start; generalize (M + 9) % 12 = r at bR; clear bY bM bD r1 s b1; omega
  rw [s]
  generalize yearStart (Y - Y / 400 * 400) = p at hs b1 ⊢
  generalize start ((M + 9) % 12) = q at hq b2 ⊢
  generalize Y / 400 = E at he r1 bR ⊢
  have r2 : Fits (p + q) ∧ Fits (p + q + (D - 1)) ∧ Fits (E * 146097 + (p + q + (D - 1))) ∧
      Fits (E * 146097 + (p + q + (D - 1)) - 719468) := by clear hr hs hq he ht s; unfold Fits; omega
  rw [sub_at (b := 719468) (j := 719468) (add_at (mul_at (b := 146097) (j := 146097) he rfl r1.1.2.2) (add_at (add_at hs hq r2.1)
    (sub_at (b := 1) (j := 1) hd rfl r1.2.2.2.2) r2.2.1) r2.2.2.1) rfl r2.2.2.2]
  omega

/-- D2: the code computes the day number. -/
theorem days_exact (d : Date) (hy : -2 ^ 40 ≤ d.year.toInt ∧ d.year.toInt ≤ 2 ^ 40)
    (hm : 1 ≤ d.month.toInt ∧ d.month.toInt ≤ 12) (hd : 1 ≤ d.day.toInt ∧ d.day.toInt ≤ 31) :
    (days_from_date d).toInt = dayNumber d.year.toInt d.month.toInt d.day.toInt := by
  have r : Fits (d.year.toInt - 1) ∧ (-2 ^ 41 ≤ d.year.toInt - 1 ∧ d.year.toInt - 1 ≤ 2 ^ 41) ∧
      (-2 ^ 41 ≤ d.year.toInt ∧ d.year.toInt ≤ 2 ^ 41) := by unfold Fits; omega
  unfold dayNumber
  by_cases h : d.month ≤ 2
  · have h' : d.month.toInt ≤ 2 := Int64.le_iff_toInt_le.mp h
    rw [ite_eq_left h', ← days_key (sub_at (b := 1) (j := 1) rfl rfl r.1) rfl rfl r.2.1 hm hd]
    simp only [days_from_date, Id.run, pure, h, decide_true, ite_true]
  · have h' : ¬ d.month.toInt ≤ 2 := fun x => h (Int64.le_iff_toInt_le.mpr x)
    rw [ite_eq_right h', ← days_key rfl rfl rfl r.2.2 hm hd]
    simp only [days_from_date, Id.run, pure, h, decide_false, Bool.false_eq_true, ite_false]

theorem date_in_year_at {y k : Int64} {Y K : Int} (hy : y.toInt = Y) (hk : k.toInt = K)
    (bY : -2 ^ 52 ≤ Y ∧ Y ≤ 2 ^ 52) (bK : 0 ≤ K ∧ K < 366) :
    (date_in_year y k).year.toInt = Y + (if monthOf K ≤ 2 then 1 else 0) ∧
      (date_in_year y k).month.toInt = monthOf K ∧ (date_in_year y k).day.toInt = dayOf K := by
  obtain ⟨p0, p1, s0, s1, _⟩ := month_facts bK
  have hm := month_of_at hk bK
  have hs := month_start_at hm ⟨p0, p1⟩
  have r : (Fits (K - start (part K)) ∧ Fits (K - start (part K) + 1)) ∧ Fits (Y + 1) ∧
      Fits (part K + 3) ∧ Fits (part K - 9) ∧ ¬ part K + 3 ≤ 2 ∧ part K - 9 ≤ 2 := by unfold Fits; omega
  have day := add_at (b := 1) (j := 1) (sub_at hk hs r.1.1) rfl r.1.2
  unfold date_in_year monthOf named dayOf
  generalize month_of k = m at hm day ⊢
  by_cases h : m < 10
  · have h' : part K < 10 := hm ▸ Int64.lt_iff_toInt_lt.mp h
    simp only [Id.run, pure, h, decide_true, ite_true, h']
    exact ⟨by rw [ite_eq_right r.2.2.2.2.1, hy]; exact (Int.add_zero Y).symm, add_at (b := 3) (j := 3) hm rfl r.2.2.1, day⟩
  · have h' : ¬ part K < 10 := fun x => h (Int64.lt_iff_toInt_lt.mpr (hm.symm ▸ x))
    simp only [Id.run, pure, h, decide_false, Bool.false_eq_true, ite_false, h']
    exact ⟨by rw [ite_eq_left r.2.2.2.2.2]; exact add_at (b := 1) (j := 1) hy rfl r.2.1, sub_at (b := 9) (j := 9) hm rfl r.2.2.2.1, day⟩

theorem date_shape (days : Int64) : date_from_days days = date_in_era (era_of_day (days + 719468))
    (days + 719468 - era_of_day (days + 719468) * 146097) := by
  unfold date_from_days; exact Id.run_pure _
theorem era_shape (era n : Int64) : date_in_era era n =
    date_in_year (era * 400 + year_of n) (n - year_start (year_of n)) := by
  unfold date_in_era; exact Id.run_pure _

theorem date_exact {days : Int64} (hd : -2 ^ 48 ≤ days.toInt ∧ days.toInt ≤ 2 ^ 48) {E a b e k : Int}
    (h : Cut a b e k) (hn : days.toInt + 719468 = E * 146097 + eraDay a b e k) :
    (date_from_days days).year.toInt = yearOf E a b e k ∧
      (date_from_days days).month.toInt = monthOf k ∧ (date_from_days days).day.toInt = dayOf k := by
  obtain ⟨bN, bY, bK⟩ := cut_bounds h
  have ys := year_found h
  have hs := year_start_cut h
  have hk : eraDay a b e k - eraDay a b e 0 = k := by unfold eraDay; omega
  generalize eraDay a b e k = N at *
  generalize eraDay a b e 0 = S at *
  have r : (Fits (days.toInt + 719468) ∧ (-2 ^ 60 ≤ days.toInt + 719468 ∧ days.toInt + 719468 ≤ 2 ^ 60)) ∧
      (146097 * E ≤ days.toInt + 719468 ∧ days.toInt + 719468 < 146097 * E + 146097) ∧
      (Fits (E * 146097) ∧ Fits (days.toInt + 719468 - E * 146097) ∧ days.toInt + 719468 - E * 146097 = N) ∧
      (Fits (E * 400) ∧ Fits (E * 400 + eraYear a b e) ∧ Fits (N - S)) ∧
      -2 ^ 52 ≤ E * 400 + eraYear a b e ∧ E * 400 + eraYear a b e ≤ 2 ^ 52 := by
    clear ys hs h; unfold Fits; omega
  have hz := add_at (a := days) (b := 719468) (j := 719468) rfl rfl r.1.1
  have he : (era_of_day (days + 719468)).toInt = E := by
    rw [era_of_day_exact (by rw [hz]; exact r.1.2), hz]; exact div_at (by decide) r.2.1
  have hN := (sub_at hz (mul_at (b := 146097) (j := 146097) he rfl r.2.2.1.1) r.2.2.1.2.1).trans r.2.2.1.2.2
  have hy := (year_of_at hN bN).trans ys
  have hS := (year_start_at hy bY).trans hs
  have hK := (sub_at hN hS r.2.2.2.1.2.2).trans hk
  rw [date_shape, era_shape]
  exact date_in_year_at (add_at (mul_at (b := 400) (j := 400) he rfl r.2.2.2.1.1) hy r.2.2.2.1.2.1) hK r.2.2.2.2 bK

theorem real_ranges {y m d : Int} (h : Real y m d) : (1 ≤ m ∧ m ≤ 12) ∧ 1 ≤ d ∧ d ≤ 31 :=
  ⟨⟨h.1, h.2.1⟩, h.2.2.1, Int.le_trans h.2.2.2 (Int.le_trans (monthLength_bounds y m).2 (longest_bounds m).2)⟩

theorem year_near (E a b e k : Int) : E * 400 + eraYear a b e ≤ yearOf E a b e k ∧
    yearOf E a b e k ≤ E * 400 + eraYear a b e + 1 := by
  unfold yearOf; generalize E * 400 + eraYear a b e = y; split <;> omega

/-- D3 (T4): a date that exists comes back from its day number. -/
theorem date_of_days (d : Date) (hy : -2 ^ 38 ≤ d.year.toInt ∧ d.year.toInt ≤ 2 ^ 38)
    (h : Real d.year.toInt d.month.toInt d.day.toInt) : date_from_days (days_from_date d) = d := by
  obtain ⟨hm, hd⟩ := real_ranges h
  obtain ⟨E, a, b, e, k, hc, h1, h2, h3⟩ := real_cut h
  have hq := cut_number (E := E) hc
  have near := year_near E a b e k
  have bounds := cut_bounds hc
  rw [h1] at near
  rw [h1, h2, h3, ← days_exact d (by omega) hm hd] at hq
  have r : (-2 ^ 48 ≤ (days_from_date d).toInt ∧ (days_from_date d).toInt ≤ 2 ^ 48) ∧
      (days_from_date d).toInt + 719468 = E * 146097 + eraDay a b e k := by omega
  obtain ⟨r1, r2, r3⟩ := date_exact r.1 hc r.2
  have q1 := Int64.toInt_inj.mp (r1.trans h1)
  have q2 := Int64.toInt_inj.mp (r2.trans h2)
  have q3 := Int64.toInt_inj.mp (r3.trans h3)
  generalize date_from_days (days_from_date d) = r at q1 q2 q3 ⊢
  cases r; cases d; cases q1; cases q2; cases q3; rfl

/-- D4 (T4): every day has a date that exists, and that date has this day number. -/
theorem days_of_date (n : Int64) (hn : -2 ^ 46 ≤ n.toInt ∧ n.toInt ≤ 2 ^ 46) :
    Real (date_from_days n).year.toInt (date_from_days n).month.toInt (date_from_days n).day.toInt ∧
      days_from_date (date_from_days n) = n := by
  obtain ⟨E, a, b, e, k, hc, hk⟩ := cut_exists (n.toInt + 719468)
  have near := year_near E a b e k
  have bounds := cut_bounds hc
  have r : (-2 ^ 48 ≤ n.toInt ∧ n.toInt ≤ 2 ^ 48) ∧ (-2 ^ 40 ≤ yearOf E a b e k ∧ yearOf E a b e k ≤ 2 ^ 40) ∧
      E * 146097 + eraDay a b e k - 719468 = n.toInt := by omega
  obtain ⟨r1, r2, r3⟩ := date_exact r.1 hc hk
  have hr := cut_real (E := E) hc
  have hq := cut_number (E := E) hc
  rw [← r1, ← r2, ← r3] at hr hq
  obtain ⟨hm, hd⟩ := real_ranges hr
  exact ⟨hr, Int64.toInt_inj.mp ((days_exact _ (by rw [r1]; exact r.2.1) hm hd).trans (hq.trans r.2.2))⟩

end Calendar
