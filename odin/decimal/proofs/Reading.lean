import Decimal

/-! Theorems about the extracted `odin/decimal`. `number` and `bounds` are the loops that the callers
write around `append_digit` and `bounds_byte`; tests compare them with vectors. -/
namespace Decimal

/-- Value of digits after n. -/
def value (base : Nat) : Nat → List Nat → Nat
  | n, [] => n
  | n, d :: ds => value base (n * base + d) ds

theorem le_value (base : Nat) (hb : 0 < base) : ∀ (ds : List Nat) (n : Nat), n ≤ value base n ds
  | [], n => Nat.le_refl n
  | d :: ds, n => Nat.le_trans (Nat.le_trans (Nat.le_mul_of_pos_right n hb) (Nat.le_add_right _ d))
      (le_value base hb ds (n * base + d))

/-- The guard is right for every base and every maximum, and nothing wraps. -/
theorem append_digit_exact (n d base most : UInt64) (hb : 0 < base.toNat) :
    ∃ r, append_digit n d base most = some r ∧
      (r.ok = true ↔ n.toNat * base.toNat + d.toNat ≤ most.toNat) ∧
      (r.ok = true → r.u_value.toNat = n.toNat * base.toNat + d.toNat) ∧
      (r.ok = false → r.u_value = 0) := by
  have h0 : base ≠ 0 := by intro e; rw [e] at hb; exact absurd hb (by decide)
  by_cases h1 : d > most
  · have h1' := UInt64.lt_iff_toNat_lt.mp h1
    refine ⟨⟨0, false⟩, by simp [append_digit, h1], ?_, by simp, by simp⟩
    constructor
    · intro h; cases h
    · intro h; omega
  · have h1' : d.toNat ≤ most.toNat := by
      have : ¬ most.toNat < d.toNat := fun x => h1 (UInt64.lt_iff_toNat_lt.mpr x)
      omega
    have hs : (most - d).toNat = most.toNat - d.toNat :=
      UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h1')
    have key : n.toNat ≤ (most.toNat - d.toNat) / base.toNat ↔
        n.toNat * base.toNat + d.toNat ≤ most.toNat := by
      rw [Nat.le_div_iff_mul_le hb]; omega
    by_cases h2 : n > (most - d) / base
    · have h2' := UInt64.lt_iff_toNat_lt.mp h2
      rw [UInt64.toNat_div, hs] at h2'
      refine ⟨⟨0, false⟩, by simp [append_digit, raven_div_u64, h0, h1, h2], ?_, by simp, by simp⟩
      constructor
      · intro h; cases h
      · intro h; have := key.mpr h; omega
    · have h2' : n.toNat ≤ (most.toNat - d.toNat) / base.toNat := by
        have : ¬ ((most - d) / base).toNat < n.toNat := fun x => h2 (UInt64.lt_iff_toNat_lt.mpr x)
        rw [UInt64.toNat_div, hs] at this; omega
      have h3 := key.mp h2'
      have h64 := most.toNat_lt
      refine ⟨⟨n * base + d, true⟩, by simp [append_digit, raven_div_u64, h0, h1, h2], ?_, ?_, by simp⟩
      · simp [h3]
      · intro _
        show (n * base + d).toNat = _
        rw [UInt64.toNat_add, UInt64.toNat_mul, Nat.mod_eq_of_lt (a := n.toNat * base.toNat) (by omega)]
        exact Nat.mod_eq_of_lt (by omega)

/-- The loop of a reader over digits. -/
def number (base most : UInt64) : UInt64 → List UInt64 → Option UInt64
  | n, [] => some n
  | n, d :: ds => match append_digit n d base most with
    | some r => if r.ok then number base most r.u_value ds else none
    | none => none

/-- T1: the value is returned exactly if it is at most `most`; else the text is refused. -/
theorem number_exact (base most : UInt64) (hb : 0 < base.toNat) : ∀ (ds : List UInt64) (n : UInt64),
    n.toNat ≤ most.toNat →
      (value base.toNat n.toNat (ds.map UInt64.toNat) ≤ most.toNat →
        ∃ v, number base most n ds = some v ∧ v.toNat = value base.toNat n.toNat (ds.map UInt64.toNat)) ∧
      (most.toNat < value base.toNat n.toNat (ds.map UInt64.toNat) → number base most n ds = none)
  | [], n, hn => ⟨fun _ => ⟨n, rfl, rfl⟩, fun h => absurd h (by simp only [List.map_nil, value]; omega)⟩
  | d :: ds, n, hn => by
    obtain ⟨r, h1, h2, h3, _⟩ := append_digit_exact n d base most hb
    simp only [List.map_cons, value, number, h1]
    by_cases hr : r.ok = true
    · have ih := number_exact base most hb ds r.u_value (by rw [h3 hr]; exact h2.mp hr)
      rw [h3 hr] at ih
      simpa only [hr, ite_true] using ih
    · have hl := le_value base.toNat hb (ds.map UInt64.toNat) (n.toNat * base.toNat + d.toNat)
      have hq : ¬ n.toNat * base.toNat + d.toNat ≤ most.toNat := fun x => hr (h2.mpr x)
      refine ⟨fun h => absurd h (by omega), fun _ => by simp [hr]⟩

/-! ## Ranges -/

theorem resolve_open (f l c s : UInt64) :
    (f.toNat < s.toNat → ∃ e, resolve .Open f l c s = ⟨f, e, true⟩ ∧ e.toNat = s.toNat - 1) ∧
    (s.toNat ≤ f.toNat → resolve .Open f l c s = ⟨0, 0, false⟩) := by
  have one : (1 : UInt64).toNat = 1 := rfl
  constructor
  · intro h
    have h0 : s ≠ 0 := by intro e; rw [e] at h; exact absurd h (Nat.not_lt_zero _)
    have hs : (s - 1).toNat = s.toNat - 1 := by
      rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by rw [one]; omega)), one]
    have h1 : ¬ s ≤ f := fun x => by have := UInt64.le_iff_toNat_le.mp x; omega
    exact ⟨s - 1, by simp [resolve, Id.run, pure, h0, h1], hs⟩
  · intro h
    by_cases h0 : s = 0
    · simp [resolve, Id.run, pure, h0]
    · have h1 : s ≤ f := UInt64.le_iff_toNat_le.mpr h
      simp [resolve, Id.run, pure, h0, h1]

theorem resolve_closed (f l c s : UInt64) :
    (f.toNat ≤ l.toNat ∧ f.toNat < s.toNat → ∃ e, resolve .Closed f l c s = ⟨f, e, true⟩ ∧
      e.toNat = min l.toNat (s.toNat - 1)) ∧
    (¬ (f.toNat ≤ l.toNat ∧ f.toNat < s.toNat) → resolve .Closed f l c s = ⟨0, 0, false⟩) := by
  have one : (1 : UInt64).toNat = 1 := rfl
  constructor
  · intro ⟨h, h'⟩
    have h0 : s ≠ 0 := by intro e; rw [e] at h'; exact absurd h' (Nat.not_lt_zero _)
    have hs : (s - 1).toNat = s.toNat - 1 := by
      rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by rw [one]; omega)), one]
    have h1 : ¬ s ≤ f := fun x => by have := UInt64.le_iff_toNat_le.mp x; omega
    have h2 : ¬ l < f := fun x => by have := UInt64.lt_iff_toNat_lt.mp x; omega
    by_cases h3 : l < s - 1
    · have h3' := UInt64.lt_iff_toNat_lt.mp h3
      exact ⟨l, by simp [resolve, Id.run, pure, h0, h1, h2, h3], by omega⟩
    · have h3' : ¬ l.toNat < (s - 1).toNat := fun x => h3 (UInt64.lt_iff_toNat_lt.mpr x)
      exact ⟨s - 1, by simp [resolve, Id.run, pure, h0, h1, h2, h3], by omega⟩
  · intro h
    by_cases h0 : s = 0
    · simp [resolve, Id.run, pure, h0]
    by_cases h1 : s ≤ f
    · simp [resolve, Id.run, pure, h0, h1]
    · have h1' : ¬ s.toNat ≤ f.toNat := fun x => h1 (UInt64.le_iff_toNat_le.mpr x)
      have h2 : l < f := UInt64.lt_iff_toNat_lt.mpr (by omega)
      simp [resolve, Id.run, pure, h0, h1, h2]

theorem resolve_suffix (f l c s : UInt64) :
    (0 < c.toNat ∧ 0 < s.toNat → ∃ a e, resolve .Suffix f l c s = ⟨a, e, true⟩ ∧
      a.toNat = s.toNat - min c.toNat s.toNat ∧ e.toNat = s.toNat - 1) ∧
    (¬ (0 < c.toNat ∧ 0 < s.toNat) → resolve .Suffix f l c s = ⟨0, 0, false⟩) := by
  have one : (1 : UInt64).toNat = 1 := rfl
  have zero : (0 : UInt64).toNat = 0 := rfl
  constructor
  · intro ⟨h, h'⟩
    have h0 : s ≠ 0 := by intro e; rw [e] at h'; exact absurd h' (Nat.not_lt_zero _)
    have h1 : c ≠ 0 := by intro e; rw [e] at h; exact absurd h (Nat.not_lt_zero _)
    have hs : (s - 1).toNat = s.toNat - 1 := by
      rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by rw [one]; omega)), one]
    by_cases h2 : c < s
    · have h2' := UInt64.lt_iff_toNat_lt.mp h2
      refine ⟨s - c, s - 1, by simp [resolve, Id.run, pure, h0, h1, h2], ?_, hs⟩
      rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega))]; omega
    · have h2' : ¬ c.toNat < s.toNat := fun x => h2 (UInt64.lt_iff_toNat_lt.mpr x)
      exact ⟨0, s - 1, by simp [resolve, Id.run, pure, h0, h1, h2], by omega, hs⟩
  · intro h
    by_cases h0 : s = 0
    · simp [resolve, Id.run, pure, h0]
    · have h0' : s.toNat ≠ 0 := fun e => h0 (UInt64.toNat_inj.mp e)
      have h1 : c = 0 := UInt64.toNat_inj.mp (by omega)
      simp [resolve, Id.run, pure, h0, h1]

/-! ## The text of a Content-Range, after `bytes ` -/

/-- What the loop over the text does with a state. -/
def run (b : Bounds) (cs : List UInt8) : Option Bounds := cs.foldlM bounds_byte b
def Digits (cs : List UInt8) : Prop := cs ≠ [] ∧ ∀ c ∈ cs, 48 ≤ c.toNat ∧ c.toNat ≤ 57
def valueOf (cs : List UInt8) : Nat := value 10 0 (cs.map fun c => c.toNat - 48)
def old (b : Bounds) : UInt64 := match b.phase with | .First => b.first | .Last => b.last | _ => b.total
def put (b : Bounds) (v : UInt64) : Bounds := match b.phase with
  | .First => { b with first := v, u_some := true }
  | .Last => { b with last := v, u_some := true }
  | _ => { b with total := v, u_some := true }
def bad : Bounds := ⟨.Bad, false, 0, 0, 0⟩

theorem bad_stays : ∀ cs, run bad cs = some bad
  | [] => rfl
  | c :: cs => by
    show (bounds_byte bad c).bind (fun b => run b cs) = some bad
    have : bounds_byte bad c = some bad := by simp [bounds_byte, bad]
    rw [this]; exact bad_stays cs

theorem digit_byte (b : Bounds) (c : UInt8) (hb : b.phase ≠ .Bad) (h : 48 ≤ c.toNat ∧ c.toNat ≤ 57) :
    ((old b).toNat * 10 + (c.toNat - 48) < 2 ^ 64 → ∃ v, bounds_byte b c = some (put b v) ∧
      v.toNat = (old b).toNat * 10 + (c.toNat - 48)) ∧
    (2 ^ 64 ≤ (old b).toNat * 10 + (c.toNat - 48) → bounds_byte b c = some bad) := by
  have h1 : 48 ≤ c := UInt8.le_iff_toNat_le.mpr h.1
  have h2 : c ≤ 57 := UInt8.le_iff_toNat_le.mpr h.2
  have hd : (raven_ofint_u64 ((c - 48).toNat : Int)).toNat = c.toNat - 48 := by
    unfold raven_ofint_u64
    rw [UInt8.toNat_sub_of_le _ _ h1, UInt64.toNat_ofNat', show (48 : UInt8).toNat = 48 from rfl]; omega
  obtain ⟨r, e1, e2, e3, _⟩ := append_digit_exact (old b) (raven_ofint_u64 ((c - 48).toNat : Int)) 10
    18446744073709551615 (by decide)
  rw [hd, show (10 : UInt64).toNat = 10 from rfl] at e2 e3
  rw [show (18446744073709551615 : UInt64).toNat = 18446744073709551615 from rfl] at e2
  constructor
  · intro hv
    have ok := e2.mpr (by omega)
    refine ⟨r.u_value, ?_, e3 ok⟩
    rcases b with ⟨p, s, f, l, t⟩
    cases p <;> simp [old] at e1 <;> simp_all [bounds_byte, put]
  · intro hv
    have ok : r.ok = false := by
      cases hr : r.ok with
      | false => rfl
      | true => have := e2.mp hr; omega
    rcases b with ⟨p, s, f, l, t⟩
    cases p <;> simp [old] at e1 <;> simp_all [bounds_byte, bad]

def AllDigits (cs : List UInt8) : Prop := ∀ c ∈ cs, 48 ≤ c.toNat ∧ c.toNat ≤ 57
theorem run_append (b : Bounds) (xs ys : List UInt8) : run b (xs ++ ys) = (run b xs).bind fun b' => run b' ys := by
  unfold run; rw [List.foldlM_append]; rfl
theorem run_cons (b : Bounds) (c : UInt8) (cs : List UInt8) :
    run b (c :: cs) = (bounds_byte b c).bind fun b' => run b' cs := rfl
theorem value_append (base : Nat) : ∀ (xs ys : List Nat) (n : Nat), value base n (xs ++ ys) = value base (value base n xs) ys
  | [], _, _ => rfl
  | x :: xs, ys, n => value_append base xs ys (n * base + x)
theorem valueOf_snoc (cs : List UInt8) (c : UInt8) : valueOf (cs ++ [c]) = valueOf cs * 10 + (c.toNat - 48) := by
  unfold valueOf; rw [List.map_append, value_append]; rfl

/-- What a state says about the text before it. -/
def Says (b : Bounds) (cs : List UInt8) : Prop := match b.phase with
  | .First => AllDigits cs ∧ (b.u_some = true ↔ cs ≠ []) ∧ b.first.toNat = valueOf cs ∧
      b.last = 0 ∧ b.total = 0
  | .Last => ∃ f l, Digits f ∧ AllDigits l ∧ cs = f ++ 45 :: l ∧ (b.u_some = true ↔ l ≠ []) ∧
      b.first.toNat = valueOf f ∧ b.last.toNat = valueOf l ∧ b.total = 0
  | .Total => ∃ f l t, Digits f ∧ Digits l ∧ AllDigits t ∧ cs = f ++ 45 :: (l ++ 47 :: t) ∧
      (b.u_some = true ↔ t ≠ []) ∧ b.first.toNat = valueOf f ∧ b.last.toNat = valueOf l ∧ b.total.toNat = valueOf t
  | .Bad => True

theorem all_snoc {cs : List UInt8} {c : UInt8} (h : AllDigits cs) (hc : 48 ≤ c.toNat ∧ c.toNat ≤ 57) :
    AllDigits (cs ++ [c]) := by
  intro x hx; rcases List.mem_append.mp hx with h1 | h1
  · exact h x h1
  · rw [List.mem_singleton.mp h1]; exact hc

theorem says_step (b : Bounds) (cs : List UInt8) (c : UInt8) (h : Says b cs) :
    ∃ b', bounds_byte b c = some b' ∧ Says b' (cs ++ [c]) := by
  by_cases hbad : b.phase = .Bad
  · exact ⟨bad, by simp [bounds_byte, hbad, bad], trivial⟩
  by_cases hc : 48 ≤ c.toNat ∧ c.toNat ≤ 57
  · obtain ⟨d1, d2⟩ := digit_byte b c hbad hc
    by_cases hv : (old b).toNat * 10 + (c.toNat - 48) < 2 ^ 64
    · obtain ⟨v, e, ev⟩ := d1 hv
      refine ⟨_, e, ?_⟩
      rcases b with ⟨p, s, x, y, z⟩
      cases p
      · obtain ⟨h1, _, h3, h4⟩ := h
        refine ⟨all_snoc h1 hc, by simp [put], ?_, h4⟩
        rw [valueOf_snoc, ← h3]; exact ev
      · obtain ⟨f, l, h1, h2, h3, _, h5, h6, h7⟩ := h
        refine ⟨f, l ++ [c], h1, all_snoc h2 hc, by simp [h3], by simp [put], h5, ?_, h7⟩
        rw [valueOf_snoc, ← h6]; exact ev
      · obtain ⟨f, l, t, h1, h2, h3, h4, _, h6, h7, h8⟩ := h
        refine ⟨f, l, t ++ [c], h1, h2, all_snoc h3 hc, by simp [h4], by simp [put], h6, h7, ?_⟩
        rw [valueOf_snoc, ← h8]; exact ev
      · exact absurd rfl hbad
    · exact ⟨bad, d2 (by omega), trivial⟩
  · have hn : (decide (c ≥ 48) && decide (c ≤ 57)) = false := by
      cases hq : (decide (c ≥ 48) && decide (c ≤ 57)) with
      | false => rfl
      | true =>
        rw [Bool.and_eq_true, decide_eq_true_eq, decide_eq_true_eq] at hq
        exact absurd ⟨UInt8.le_iff_toNat_le.mp hq.1, UInt8.le_iff_toNat_le.mp hq.2⟩ hc
    rcases b with ⟨p, s, x, y, z⟩
    cases s
    · exact ⟨bad, by simp only [bounds_byte, hn]; simp [bad], trivial⟩
    · cases p
      · by_cases h45 : c = 45
        · subst h45
          obtain ⟨h1, h2, h3, h4, h5⟩ := h
          subst h4
          exact ⟨⟨.Last, false, x, 0, z⟩, by simp [bounds_byte], cs, [], ⟨h2.mp rfl, h1⟩,
            fun _ h => absurd h List.not_mem_nil, rfl, by simp, h3, rfl, h5⟩
        · exact ⟨bad, by simp only [bounds_byte, hn]; simp [bad, h45], trivial⟩
      · by_cases h47 : c = 47
        · subst h47
          obtain ⟨f, l, h1, h2, h3, h4, h5, h6, h7⟩ := h
          subst h7
          exact ⟨⟨.Total, false, x, y, 0⟩, by simp [bounds_byte], f, l, [], h1, ⟨h4.mp rfl, h2⟩,
            fun _ h => absurd h List.not_mem_nil, by simp [h3], by simp, h5, h6, rfl⟩
        · exact ⟨bad, by simp only [bounds_byte, hn]; simp [bad, h47], trivial⟩
      · exact ⟨bad, by simp only [bounds_byte, hn]; simp [bad], trivial⟩
      · exact absurd rfl hbad

theorem says_run : ∀ (cs before : List UInt8) (b : Bounds), Says b before →
    ∃ b', run b cs = some b' ∧ Says b' (before ++ cs)
  | [], before, b, h => ⟨b, rfl, by rw [List.append_nil]; exact h⟩
  | c :: cs, before, b, h => by
    obtain ⟨b1, e1, h1⟩ := says_step b before c h
    obtain ⟨b2, e2, h2⟩ := says_run cs (before ++ [c]) b1 h1
    refine ⟨b2, by rw [run_cons, e1]; exact e2, ?_⟩
    rw [List.append_assoc] at h2; exact h2

def zero : Bounds := ⟨.First, false, 0, 0, 0⟩

/-- Digits after a state add up, or the state becomes bad. -/
theorem run_digits : ∀ (ds : List UInt8) (b : Bounds), b.phase ≠ .Bad → AllDigits ds → ds ≠ [] →
    value 10 (old b).toNat (ds.map fun c => c.toNat - 48) < 2 ^ 64 →
    ∃ v, run b ds = some (put b v) ∧ v.toNat = value 10 (old b).toNat (ds.map fun c => c.toNat - 48)
  | [], _, _, _, h, _ => absurd rfl h
  | c :: ds, b, hb, hd, _, hv => by
    have hl := le_value 10 (by decide) (ds.map fun c => c.toNat - 48) ((old b).toNat * 10 + (c.toNat - 48))
    simp only [List.map_cons, value] at hv
    obtain ⟨v, e, ev⟩ := (digit_byte b c hb (hd c List.mem_cons_self)).1 (by omega)
    have ho : old (put b v) = v := by rcases b with ⟨p, s, x, y, z⟩; cases p <;> first | rfl | exact absurd rfl hb
    have hq : (put b v).phase ≠ .Bad := by rcases b with ⟨p, s, x, y, z⟩; cases p <;> first | exact hb | simp [put]
    have hpp : ∀ w, put (put b v) w = put b w := by
      intro w; rcases b with ⟨p, s, x, y, z⟩; cases p <;> first | rfl | exact absurd rfl hb
    rw [run_cons, e]
    by_cases hn : ds = []
    · subst hn; exact ⟨v, rfl, ev⟩
    · obtain ⟨w, e2, ew⟩ := run_digits ds (put b v) hq (fun x h => hd x (List.mem_cons_of_mem _ h)) hn
        (by rw [ho, ev]; exact hv)
      refine ⟨w, by rw [← hpp w]; exact e2, ?_⟩
      rw [ew, ho, ev]; rfl

/-- T3: a text is accepted, with these numbers, exactly if it is three numbers in this order and form. -/
theorem content_range_exact (cs : List UInt8) (x y z : UInt64) :
    (∃ b, run zero cs = some b ∧ bounds_ok b = true ∧ b.first = x ∧ b.last = y ∧ b.total = z) ↔
    ∃ f l t, Digits f ∧ Digits l ∧ Digits t ∧ cs = f ++ 45 :: (l ++ 47 :: t) ∧
      valueOf f = x.toNat ∧ valueOf l = y.toNat ∧ valueOf t = z.toNat ∧
      x.toNat ≤ y.toNat ∧ y.toNat < z.toNat := by
  constructor
  · rintro ⟨b, e, ok, rfl, rfl, rfl⟩
    obtain ⟨b', e', h⟩ := says_run cs [] zero ⟨fun _ h => absurd h List.not_mem_nil, by simp [zero], rfl, rfl, rfl⟩
    rw [e] at e'; cases e'
    simp only [bounds_ok, Id.run, pure, Bool.and_eq_true, decide_eq_true_eq] at ok
    obtain ⟨⟨⟨o1, o2⟩, o3⟩, o4⟩ := ok
    rcases b with ⟨p, s, x, y, z⟩
    cases o1
    obtain ⟨f, l, t, h1, h2, h3, h4, h5, h6, h7, h8⟩ := h
    exact ⟨f, l, t, h1, h2, ⟨h5.mp o2, h3⟩, by simpa using h4, h6.symm, h7.symm, h8.symm,
      UInt64.le_iff_toNat_le.mp o3, UInt64.lt_iff_toNat_lt.mp o4⟩
  · rintro ⟨f, l, t, h1, h2, h3, rfl, vx, vy, vz, h4, h5⟩
    obtain ⟨a, e1, e1'⟩ := run_digits f zero (by simp [zero]) h1.2 h1.1 (by have := x.toNat_lt; unfold valueOf at vx; exact vx ▸ this)
    obtain ⟨b, e2, e2'⟩ := run_digits l ⟨.Last, false, a, 0, 0⟩ (by simp) h2.2 h2.1 (by have := y.toNat_lt; unfold valueOf at vy; exact vy ▸ this)
    obtain ⟨c, e3, e3'⟩ := run_digits t ⟨.Total, false, a, b, 0⟩ (by simp) h3.2 h3.1 (by have := z.toNat_lt; unfold valueOf at vz; exact vz ▸ this)
    have ha : a = x := UInt64.toNat_inj.mp (e1'.trans vx)
    have hb : b = y := UInt64.toNat_inj.mp (e2'.trans vy)
    have hc : c = z := UInt64.toNat_inj.mp (e3'.trans vz)
    subst ha; subst hb; subst hc
    have s1 : bounds_byte (put zero a) 45 = some ⟨.Last, false, a, 0, 0⟩ := by simp [bounds_byte, put, zero]
    have s2 : bounds_byte (put ⟨.Last, false, a, 0, 0⟩ b) 47 = some ⟨.Total, false, a, b, 0⟩ := by simp [bounds_byte, put]
    refine ⟨⟨.Total, true, a, b, c⟩, ?_, ?_, rfl, rfl, rfl⟩
    · rw [run_append, e1]; show run (put zero a) (45 :: (l ++ 47 :: t)) = _
      rw [run_cons, s1]; show run _ (l ++ 47 :: t) = _
      rw [run_append, e2]; show run (put _ b) (47 :: t) = _
      rw [run_cons, s2]; exact e3
    · have o1 := UInt64.le_iff_toNat_le.mpr h4
      have o2 := UInt64.lt_iff_toNat_lt.mpr h5
      simp [bounds_ok, Id.run, pure, o1, o2]

end Decimal
