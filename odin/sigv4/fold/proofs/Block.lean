import Words

/-! What a signature says about the headers. `block` is the header part of the canonical request as
`canonical_request_into` writes it, for the names that `sign_impl` collects. Names, the comma and the
sort are written here from that code; a test compares them with the real canonical request for every
short list of headers. Only `lower` and `blank_byte` are extracted. -/
namespace Fold

abbrev Header := Text × Text

def low (n : Text) : Text := n.map lower

/-- The values of one name, collapsed, in the order of the headers. -/
def valuesOf (n : Text) (hs : List Header) : List Text :=
  (hs.filter (fun h => low h.1 = n)).map (fun h => collapse h.2)

def commas : List Text → Text
  | [] => []
  | v :: vs => v ++ vs.flatMap (fun w => 44 :: w)

def line (hs : List Header) (n : Text) : Text := n ++ 58 :: (commas (valuesOf n hs) ++ [10])

def block (names : List Text) (hs : List Header) : Text := names.flatMap (line hs)

/-- The signed names: rising, so each once, and exactly those of the headers in lower case. -/
structure Signed (names : List Text) (hs : List Header) : Prop where
  rising : names.Pairwise (· < ·)
  exact : ∀ n, n ∈ names ↔ ∃ h ∈ hs, low h.1 = n

theorem rising_unique : ∀ a b : List Text, a.Pairwise (· < ·) → b.Pairwise (· < ·) →
    (∀ n, n ∈ a ↔ n ∈ b) → a = b
  | [], [], _, _, _ => rfl
  | [], y :: _, _, _, h => absurd ((h y).mpr List.mem_cons_self) (by simp)
  | x :: _, [], _, _, h => absurd ((h x).mp List.mem_cons_self) (by simp)
  | x :: a, y :: b, ha, hb, h => by
    have ha' := List.pairwise_cons.mp ha
    have hb' := List.pairwise_cons.mp hb
    have e : x = y := by
      rcases List.mem_cons.mp ((h x).mp List.mem_cons_self) with e | hx
      · exact e
      · rcases List.mem_cons.mp ((h y).mpr List.mem_cons_self) with e | hy
        · exact e.symm
        · exact absurd (List.lt_trans (ha'.1 y hy) (hb'.1 x hx)) (List.lt_irrefl _)
    subst e
    have t : ∀ n, n ∈ a ↔ n ∈ b := by
      intro n
      constructor
      · intro hn
        rcases List.mem_cons.mp ((h n).mp (List.mem_cons_of_mem _ hn)) with e | hn'
        · subst e; exact absurd (ha'.1 n hn) (List.lt_irrefl _)
        · exact hn'
      · intro hn
        rcases List.mem_cons.mp ((h n).mpr (List.mem_cons_of_mem _ hn)) with e | hn'
        · subst e; exact absurd (hb'.1 n hn) (List.lt_irrefl _)
        · exact hn'
    rw [rising_unique a b ha'.2 hb'.2 t]

theorem valuesOf_some (n : Text) (hs : List Header) :
    valuesOf n hs ≠ [] ↔ ∃ h ∈ hs, low h.1 = n := by
  simp [valuesOf, List.filter_eq_nil_iff]

/-- H2: only the values of each name and their order count. Names may come in any order. -/
theorem order_free (a b : List Text) (hs gs : List Header) (ha : Signed a hs) (hb : Signed b gs)
    (h : ∀ n, valuesOf n hs = valuesOf n gs) : a = b ∧ block a hs = block b gs := by
  have e : a = b := by
    apply rising_unique a b ha.rising hb.rising
    intro n
    rw [ha.exact, hb.exact, ← valuesOf_some, ← valuesOf_some, h n]
  subst e
  refine ⟨rfl, ?_⟩
  have l : line hs = line gs := by funext n; simp [line, h n]
  rw [block, l, block]

/-- H2: so two neighbours with different names may change places. -/
theorem swap (a b : List Text) (p q : List Header) (x y : Header) (hn : low x.1 ≠ low y.1)
    (ha : Signed a (p ++ x :: y :: q)) (hb : Signed b (p ++ y :: x :: q)) :
    a = b ∧ block a (p ++ x :: y :: q) = block b (p ++ y :: x :: q) := by
  apply order_free a b _ _ ha hb
  intro n
  by_cases h1 : low x.1 = n
  · have h2 : ¬ low y.1 = n := fun e => hn (h1.trans e.symm)
    simp [valuesOf, h1, h2]
  · by_cases h2 : low y.1 = n <;> simp [valuesOf, h1, h2]

/-! ## The other direction: the text fixes the names and what is signed for each. -/

/-- What `validate_headers` makes sure of, as far as it matters here. -/
def Plain (hs : List Header) : Prop := ∀ h ∈ hs, 58 ∉ h.1 ∧ 10 ∉ h.1 ∧ 10 ∉ h.2

theorem lower_keeps (c : UInt8) : (lower c = 58 → c = 58) ∧ (lower c = 10 → c = 10) := by
  revert c; decide +kernel

theorem low_plain (n : Text) (h : 58 ∉ n ∧ 10 ∉ n) : 58 ∉ low n ∧ 10 ∉ low n := by
  constructor <;> intro e <;> obtain ⟨c, hc, e⟩ := List.mem_map.mp e
  · exact h.1 ((lower_keeps c).1 e ▸ hc)
  · exact h.2 ((lower_keeps c).2 e ▸ hc)

theorem commas_plain (vs : List Text) (h : ∀ v ∈ vs, 10 ∉ v) : 10 ∉ commas vs := by
  cases vs with
  | nil => simp [commas]
  | cons v vs =>
    intro e
    simp only [commas, List.mem_append, List.mem_flatMap] at e
    rcases e with e | ⟨w, hw, e⟩
    · exact h v List.mem_cons_self e
    · rcases List.mem_cons.mp e with e | e
      · exact absurd e (by decide)
      · exact h w (List.mem_cons_of_mem _ hw) e

theorem values_plain (n : Text) (hs : List Header) (h : Plain hs) : 10 ∉ commas (valuesOf n hs) := by
  apply commas_plain
  intro v hv
  obtain ⟨x, hx, rfl⟩ := List.mem_map.mp hv
  intro e
  rcases write_mem x.2 _ 10 e with e | e
  · exact absurd e (by decide)
  · exact (h x (List.mem_filter.mp hx).1).2.2 e.1

theorem names_plain (a : List Text) (hs : List Header) (ha : Signed a hs) (h : Plain hs) :
    ∀ n ∈ a, 58 ∉ n ∧ 10 ∉ n := by
  intro n hn
  obtain ⟨x, hx, rfl⟩ := (ha.exact n).mp hn
  exact low_plain x.1 ⟨(h x hx).1, (h x hx).2.1⟩

/-- A text up to the first `s` is found again. -/
theorem split_at (s : UInt8) : ∀ a b x y : Text, s ∉ a → s ∉ b → a ++ s :: x = b ++ s :: y →
    a = b ∧ x = y
  | [], [], _, _, _, _, h => by simpa using h
  | [], c :: b, _, _, _, hb, h => by
    simp only [List.nil_append, List.cons_append, List.cons.injEq] at h
    exact absurd (h.1 ▸ List.mem_cons_self) hb
  | c :: a, [], _, _, ha, _, h => by
    simp only [List.nil_append, List.cons_append, List.cons.injEq] at h
    exact absurd (h.1 ▸ List.mem_cons_self) ha
  | c :: a, d :: b, x, y, ha, hb, h => by
    simp only [List.cons_append, List.cons.injEq] at h
    have r := split_at s a b x y (fun e => ha (List.mem_cons_of_mem _ e))
      (fun e => hb (List.mem_cons_of_mem _ e)) h.2
    exact ⟨by rw [h.1, r.1], r.2⟩

theorem block_fixes (hs gs : List Header) (ph : Plain hs) (pg : Plain gs) :
    ∀ a b : List Text, (∀ n ∈ a, 58 ∉ n ∧ 10 ∉ n) → (∀ n ∈ b, 58 ∉ n ∧ 10 ∉ n) →
      block a hs = block b gs →
      a = b ∧ ∀ n ∈ a, commas (valuesOf n hs) = commas (valuesOf n gs)
  | [], [], _, _, _ => by simp
  | [], n :: b, _, _, h => by simp [block, line] at h
  | n :: a, [], _, _, h => by simp [block, line] at h
  | n :: a, m :: b, ha, hb, h => by
    have h' : n ++ 58 :: (commas (valuesOf n hs) ++ 10 :: block a hs) =
        m ++ 58 :: (commas (valuesOf m gs) ++ 10 :: block b gs) := by
      simpa [block, line] using h
    obtain ⟨rfl, r⟩ := split_at 58 _ _ _ _ (ha n List.mem_cons_self).1 (hb m List.mem_cons_self).1 h'
    obtain ⟨v, r⟩ := split_at 10 _ _ _ _ (values_plain n hs ph) (values_plain n gs pg) r
    obtain ⟨rfl, t⟩ := block_fixes hs gs ph pg a b (fun x hx => ha x (List.mem_cons_of_mem _ hx))
      (fun x hx => hb x (List.mem_cons_of_mem _ hx)) r
    refine ⟨rfl, ?_⟩
    intro x hx
    rcases List.mem_cons.mp hx with rfl | hx
    · exact v
    · exact t x hx

/-- H5: two heads whose signed header texts are equal have the same names, and for each name the same
collapsed values, joined by commas. No header value can pass for another header. -/
theorem text_fixes (a b : List Text) (hs gs : List Header) (ha : Signed a hs) (hb : Signed b gs)
    (ph : Plain hs) (pg : Plain gs) (h : block a hs = block b gs) :
    a = b ∧ ∀ n ∈ a, commas (valuesOf n hs) = commas (valuesOf n gs) :=
  block_fixes hs gs ph pg a b (names_plain a hs ha ph) (names_plain b gs hb pg) h

/-- The rule for names: capitals only, and a second pass changes nothing. -/
theorem lower_exact (c : UInt8) :
    lower c = (if 65 ≤ c ∧ c ≤ 90 then c + 32 else c) ∧ lower (lower c) = lower c := by
  revert c; decide +kernel

end Fold
