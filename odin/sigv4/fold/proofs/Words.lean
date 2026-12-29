import Fold

/-! Theorems about the extracted `odin/sigv4/fold`. `write` is the loop of `put_collapsed` in
`odin/sigv4`, written around `blank_byte`; a test compares the two on every short text. -/
namespace Fold

abbrev Text := List UInt8

def blank (c : UInt8) : Bool := c == 32 || c == 9

theorem on_blank (s : Blanks) (c : UInt8) (h : blank c = true) :
    blank_byte s c = ⟨⟨s.started, s.started⟩, false, false⟩ := by
  have h' : c = 32 ∨ c = 9 := by simpa [blank] using h
  simp [blank_byte, h', Id.run, pure]

theorem on_byte (s : Blanks) (c : UInt8) (h : blank c = false) :
    blank_byte s c = ⟨⟨true, false⟩, s.owed, true⟩ := by
  have h' : ¬ (c = 32 ∨ c = 9) := by
    intro e
    rcases e with e | e <;> subst e <;> exact absurd h (by decide)
  simp [blank_byte, h', Id.run, pure]

def write (s : Blanks) : Text → Text
  | [] => []
  | c :: l =>
    (if (blank_byte s c).space then [32] else []) ++
      ((if (blank_byte s c).keep then [c] else []) ++ write (blank_byte s c).next l)

/-- What the canonical request holds for a header value. -/
def collapse (l : Text) : Text := write ⟨false, false⟩ l

theorem write_blank (s : Blanks) (c : UInt8) (l : Text) (h : blank c = true) :
    write s (c :: l) = write ⟨s.started, s.started⟩ l := by
  simp [write, on_blank s c h]

theorem write_byte (s : Blanks) (c : UInt8) (l : Text) (h : blank c = false) :
    write s (c :: l) = (if s.owed then [32] else []) ++ c :: write ⟨true, false⟩ l := by
  simp [write, on_byte s c h]

/-! ## The rule, written down on its own: split at every blank, forget the empty pieces, and put
one space between the others. -/

def cut : Text → List Text
  | [] => [[]]
  | c :: l =>
    if blank c then [] :: cut l
    else match cut l with
      | [] => [[c]]
      | w :: ws => (c :: w) :: ws

def words (l : Text) : List Text := (cut l).filter (fun w => !w.isEmpty)

def spaced (ws : List Text) : Text := ws.flatMap (fun w => 32 :: w)

def join : List Text → Text
  | [] => []
  | w :: ws => w ++ spaced ws

theorem cut_some (l : Text) : ∃ w ws, cut l = w :: ws := by
  cases l with
  | nil => exact ⟨[], [], rfl⟩
  | cons c l =>
    by_cases h : blank c = true
    · exact ⟨[], cut l, by simp [cut, h]⟩
    · cases e : cut l with
      | nil => exact ⟨[c], [], by simp [cut, h, e]⟩
      | cons w ws => exact ⟨c :: w, ws, by simp [cut, h, e]⟩

theorem cut_blank (c : UInt8) (l : Text) (h : blank c = true) : cut (c :: l) = [] :: cut l := by
  simp [cut, h]

theorem cut_byte (c : UInt8) (l w : Text) (ws : List Text) (h : blank c = false)
    (e : cut l = w :: ws) : cut (c :: l) = (c :: w) :: ws := by
  simp [cut, h, e]

theorem write_words (l : Text) :
    (∀ w ws, cut l = w :: ws →
      write ⟨true, false⟩ l = w ++ spaced (ws.filter (fun w => !w.isEmpty))) ∧
    write ⟨true, true⟩ l = spaced (words l) ∧ write ⟨false, false⟩ l = join (words l) := by
  induction l with
  | nil =>
    refine ⟨?_, by simp [write, words, cut, spaced], by simp [write, words, cut, join]⟩
    intro w ws e
    simp only [cut, List.cons.injEq] at e
    obtain ⟨rfl, rfl⟩ := e
    simp [write, spaced]
  | cons c l ih =>
    obtain ⟨w, ws, e⟩ := cut_some l
    obtain ⟨open_, owed, start⟩ := ih
    have open' := open_ w ws e
    cases h : blank c with
    | true =>
      refine ⟨?_, ?_, ?_⟩
      · intro v vs e'
        rw [cut_blank c l h, List.cons.injEq] at e'
        obtain ⟨rfl, rfl⟩ := e'
        rw [write_blank _ c l h, owed]
        simp [words]
      · rw [write_blank _ c l h, owed]
        simp [words, cut_blank c l h]
      · rw [write_blank _ c l h, start]
        simp [words, cut_blank c l h]
    | false =>
      have e2 := cut_byte c l w ws h e
      refine ⟨?_, ?_, ?_⟩
      · intro v vs e'
        rw [e2, List.cons.injEq] at e'
        obtain ⟨rfl, rfl⟩ := e'
        rw [write_byte _ c l h, open']
        simp
      · rw [write_byte _ c l h, open']
        simp [words, e2, spaced]
      · rw [write_byte _ c l h, open']
        simp [words, e2, join]

/-- H1: for every text, the shipped rule writes its words with one space between them. -/
theorem collapse_exact (l : Text) : collapse l = join (words l) := (write_words l).2.2

/-! ## Collapsing twice -/

def Whole (w : Text) : Prop := w ≠ [] ∧ ∀ c ∈ w, blank c = false

theorem cut_clean (l : Text) : ∀ w ∈ cut l, ∀ c ∈ w, blank c = false := by
  induction l with
  | nil => simp [cut]
  | cons c l ih =>
    obtain ⟨w, ws, e⟩ := cut_some l
    rw [e] at ih
    cases h : blank c with
    | true =>
      rw [cut_blank c l h, e]
      intro v hv
      rcases List.mem_cons.mp hv with rfl | hv
      · simp
      · exact ih v hv
    | false =>
      rw [cut_byte c l w ws h e]
      intro v hv
      rcases List.mem_cons.mp hv with rfl | hv
      · intro x hx
        rcases List.mem_cons.mp hx with rfl | hx
        · exact h
        · exact ih w List.mem_cons_self x hx
      · exact ih v (List.mem_cons_of_mem _ hv)

theorem words_whole (l : Text) : ∀ w ∈ words l, Whole w := by
  intro w hw
  simp only [words, List.mem_filter] at hw
  exact ⟨by intro e; simp [e] at hw, cut_clean l w hw.1⟩

theorem cut_word (w : Text) (ws : List Text) (hw : ∀ c ∈ w, blank c = false)
    (hs : ∀ v ∈ ws, Whole v) : cut (w ++ spaced ws) = w :: ws := by
  induction w with
  | nil =>
    induction ws with
    | nil => rfl
    | cons v vs ih =>
      have hv := hs v List.mem_cons_self
      have ih := ih (fun x hx => hs x (List.mem_cons_of_mem _ hx))
      have grow : ∀ u : Text, (∀ c ∈ u, blank c = false) → cut (u ++ spaced vs) = u :: vs := by
        intro u
        induction u with
        | nil => intro _; exact ih
        | cons c u ihu =>
          intro hu
          exact cut_byte c _ u vs (hu c List.mem_cons_self)
            (ihu (fun x hx => hu x (List.mem_cons_of_mem _ hx)))
      show cut (32 :: v ++ spaced vs) = [] :: v :: vs
      rw [List.cons_append, cut_blank 32 _ (by decide), grow v hv.2]
  | cons c w ih =>
    exact cut_byte c _ w ws (hw c List.mem_cons_self)
      (ih (fun x hx => hw x (List.mem_cons_of_mem _ hx)))

theorem words_join (ws : List Text) (h : ∀ w ∈ ws, Whole w) : words (join ws) = ws := by
  cases ws with
  | nil => simp [words, join, cut]
  | cons w ws =>
    have e := cut_word w ws (h w List.mem_cons_self).2 (fun v hv => h v (List.mem_cons_of_mem _ hv))
    have k : ∀ v ∈ w :: ws, (!v.isEmpty) = true := by
      intro v hv
      cases v with
      | nil => exact absurd rfl (h [] hv).1
      | cons _ _ => rfl
    show (cut (w ++ spaced ws)).filter _ = _
    rw [e]
    exact List.filter_eq_self.mpr k

/-- H1: collapsing loses no word and makes none. -/
theorem collapse_words (l : Text) : words (collapse l) = words l := by
  rw [collapse_exact, words_join _ (words_whole l)]

/-- H1: a second pass changes nothing, so a server that collapses again signs the same text. -/
theorem collapse_twice (l : Text) : collapse (collapse l) = collapse l := by
  rw [collapse_exact (collapse l), collapse_words, ← collapse_exact]

/-! ## No blank where none belongs -/

theorem write_mem (l : Text) : ∀ s, ∀ x ∈ write s l, x = 32 ∨ (x ∈ l ∧ blank x = false) := by
  induction l with
  | nil => simp [write]
  | cons c l ih =>
    intro s x hx
    cases h : blank c with
    | true =>
      rw [write_blank s c l h] at hx
      rcases ih _ x hx with e | e
      · exact Or.inl e
      · exact Or.inr ⟨List.mem_cons_of_mem _ e.1, e.2⟩
    | false =>
      rw [write_byte s c l h, List.mem_append, List.mem_cons] at hx
      rcases hx with hx | rfl | hx
      · cases o : s.owed <;> simp [o] at hx
        exact Or.inl hx
      · exact Or.inr ⟨List.mem_cons_self, h⟩
      · rcases ih _ x hx with e | e
        · exact Or.inl e
        · exact Or.inr ⟨List.mem_cons_of_mem _ e.1, e.2⟩

/-- H1: no tab is left. -/
theorem collapse_no_tab (l : Text) : 9 ∉ collapse l := by
  intro h
  rcases write_mem l _ 9 h with e | e
  · exact absurd e (by decide)
  · exact absurd e.2 (by decide)

/-- H1: the text does not begin with a space. -/
theorem collapse_first (l r : Text) : collapse l ≠ 32 :: r := by
  induction l with
  | nil => simp [collapse, write]
  | cons c l ih =>
    cases h : blank c with
    | true => rw [collapse, write_blank _ c l h]; exact ih
    | false =>
      rw [collapse, write_byte _ c l h]
      intro e
      simp at e
      rw [e.1] at h
      exact absurd h (by decide)

theorem write_last (l : Text) : ∀ s p, write s l ≠ p ++ [32] := by
  induction l with
  | nil => simp [write]
  | cons c l ih =>
    intro s p
    cases h : blank c with
    | true => rw [write_blank s c l h]; exact ih _ p
    | false =>
      have hc : c ≠ 32 := by intro e; rw [e] at h; exact absurd h (by decide)
      have tail : ∀ p, c :: write ⟨true, false⟩ l ≠ p ++ [32] := by
        intro p e
        cases p with
        | nil => simp only [List.nil_append, List.cons.injEq] at e; exact hc e.1
        | cons y p => simp only [List.cons_append, List.cons.injEq] at e; exact ih _ p e.2
      rw [write_byte s c l h]
      cases s.owed with
      | false => simpa using tail p
      | true =>
        intro e
        cases p with
        | nil => simp at e
        | cons y p =>
          simp only [ite_true, List.cons_append, List.nil_append, List.cons.injEq] at e
          exact tail p e.2

/-- H1: nor end with one. -/
theorem collapse_last (l p : Text) : collapse l ≠ p ++ [32] := write_last l _ p

theorem write_single (l : Text) : ∀ s p q, write s l ≠ p ++ 32 :: 32 :: q := by
  induction l with
  | nil => simp [write]
  | cons c l ih =>
    intro s p q
    cases h : blank c with
    | true => rw [write_blank s c l h]; exact ih _ p q
    | false =>
      have hc : c ≠ 32 := by intro e; rw [e] at h; exact absurd h (by decide)
      have tail : ∀ p, c :: write ⟨true, false⟩ l ≠ p ++ 32 :: 32 :: q := by
        intro p e
        cases p with
        | nil => simp only [List.nil_append, List.cons.injEq] at e; exact hc e.1
        | cons y p => simp only [List.cons_append, List.cons.injEq] at e; exact ih _ p q e.2
      rw [write_byte s c l h]
      cases s.owed with
      | false => simpa using tail p
      | true =>
        intro e
        cases p with
        | nil =>
          simp only [ite_true, List.cons_append, List.nil_append, List.cons.injEq] at e
          exact hc e.2.1
        | cons y p =>
          simp only [ite_true, List.cons_append, List.nil_append, List.cons.injEq] at e
          exact tail p e.2

/-- H1: nor hold two spaces side by side. -/
theorem collapse_single (l p q : Text) : collapse l ≠ p ++ 32 :: 32 :: q := write_single l _ p q

end Fold
