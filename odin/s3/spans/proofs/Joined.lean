import Spans

/-! Theorems about the extracted `odin/s3/spans`: which ranges one request fetches, where each lies
in the answer, and that the limits hold. `plan` is the loop of the caller, written here once more;
`odin/s3/reader_plan.odin` is compared with an independent plan by its test. The sort, the requests
and the slices are outside. -/
namespace Spans

/-- A range that is not empty and ends in an object whose size is a u64. -/
def Valid (size : UInt64) (w : Want) : Prop :=
  0 < w.length.toNat ∧ w.offset.toNat + w.length.toNat ≤ size.toNat

def stop (w : Want) : Nat := w.offset.toNat + w.length.toNat -- one after the last byte
def Covers (w : Want) (b : Nat) : Prop := w.offset.toNat ≤ b ∧ b < stop w
instance (w : Want) (b : Nat) : Decidable (Covers w b) := inferInstanceAs (Decidable (_ ∧ _))

/-- `inside` does not wrap for any numbers. -/
theorem inside_exact (w : Want) (size : UInt64) :
    inside w size = true ↔ w.offset.toNat + w.length.toNat ≤ size.toNat := by
  simp only [inside, Id.run, pure, Bool.and_eq_true, decide_eq_true_eq, UInt64.le_iff_toNat_le]
  constructor
  · intro ⟨h, k⟩
    rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h)] at k; omega
  · intro h
    have h1 : w.length.toNat ≤ size.toNat := by omega
    refine ⟨h1, ?_⟩
    rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h1)]; omega

theorem one : (1 : UInt64).toNat = 1 := rfl

/-- The last byte, as the code computes it. -/
theorem last_exact (size : UInt64) (w : Want) (h : Valid size w) :
    (w.offset + (w.length - 1)).toNat = stop w - 1 := by
  obtain ⟨h0, h1⟩ := h
  have := size.toNat_lt
  rw [UInt64.toNat_add, UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by rw [one]; omega)), one,
    Nat.mod_eq_of_lt (by omega)]
  unfold stop; omega

/-- Bytes from a to b, without b, that nobody in the list asks for. -/
def unasked (l : List Want) (a n : Nat) : Nat :=
  (List.range' a n).countP (fun b => decide (∀ w ∈ l, ¬ Covers w b))

/-- What is true of a span and the ranges that were added to it, the newest first. -/
structure Good (size : UInt64) (l : Limits) (s : Span) (ws : List Want) : Prop where
  some : ws ≠ []
  valid : ∀ w ∈ ws, Valid size w
  holds : ∀ w ∈ ws, s.first.toNat ≤ w.offset.toNat ∧ stop w ≤ s.last.toNat + 1
  order : s.first.toNat ≤ s.last.toNat
  room : s.last.toNat < size.toNat
  top : ∀ w ∈ ws, ∀ b, w.offset.toNat ≤ b → b ≤ s.last.toNat →
    (∀ v ∈ ws, v.offset.toNat ≤ w.offset.toNat) → ∃ v ∈ ws, Covers v b
  extra : s.extra.toNat ≤ l.extra.toNat
  exact : s.extra.toNat = unasked ws s.first.toNat (s.last.toNat + 1 - s.first.toNat)
  span : s.last.toNat + 1 - s.first.toNat ≤ l.span.toNat ∨
    ∃ w ∈ ws, s.first.toNat = w.offset.toNat ∧ s.last.toNat + 1 = stop w

theorem unasked_zero (l : List Want) (a n : Nat) (h : ∀ b, a ≤ b → b < a + n → ∃ w ∈ l, Covers w b) :
    unasked l a n = 0 := by
  unfold unasked
  rw [List.countP_eq_zero]
  intro b hb
  obtain ⟨h1, h2⟩ := List.mem_range'_1.mp hb
  obtain ⟨w, hw, hc⟩ := h b h1 h2
  simp only [decide_eq_true_eq]
  exact fun x => x w hw hc

theorem unasked_all (l : List Want) (a n : Nat) (h : ∀ b, a ≤ b → b < a + n → ∀ w ∈ l, ¬ Covers w b) :
    unasked l a n = n := by
  unfold unasked
  rw [List.countP_eq_length.mpr, List.length_range']
  intro b hb
  obtain ⟨h1, h2⟩ := List.mem_range'_1.mp hb
  exact decide_eq_true (h b h1 h2)

theorem unasked_split (l : List Want) (a m n : Nat) :
    unasked l a (m + n) = unasked l a m + unasked l (a + m) n := by
  unfold unasked
  rw [← List.countP_append, List.range'_append_1]

theorem unasked_same (l k : List Want) (a n : Nat)
    (h : ∀ b, a ≤ b → b < a + n → ((∀ w ∈ l, ¬ Covers w b) ↔ (∀ w ∈ k, ¬ Covers w b))) :
    unasked l a n = unasked k a n := by
  unfold unasked
  apply List.countP_congr
  intro b hb
  obtain ⟨h1, h2⟩ := List.mem_range'_1.mp hb
  simp only [decide_eq_true_eq]
  exact h b h1 h2

theorem single_good (size : UInt64) (l : Limits) (w : Want) (h : Valid size w) :
    Good size l (single w) [w] := by
  have hl := last_exact size w h
  obtain ⟨h0, h1⟩ := h
  have hs : stop w = w.offset.toNat + w.length.toNat := rfl
  have hc : ∀ b, w.offset.toNat ≤ b → b ≤ stop w - 1 → ∃ v ∈ [w], Covers v b := fun b x y =>
    ⟨w, List.mem_singleton.mpr rfl, x, by omega⟩
  constructor
  · simp
  · intro v hv; rw [List.mem_singleton.mp hv]; exact ⟨h0, h1⟩
  · intro v hv; rw [List.mem_singleton.mp hv]
    simp only [single, Id.run, pure, hl]; omega
  · simp only [single, Id.run, pure, hl]; omega
  · simp only [single, Id.run, pure, hl]; omega
  · intro v hv b h2 h3 _
    rw [List.mem_singleton.mp hv] at h2
    simp only [single, Id.run, pure, hl] at h3
    exact hc b h2 h3
  · exact Nat.zero_le _
  · simp only [single, Id.run, pure, hl]
    rw [unasked_zero]; rfl
    intro b h2 h3; exact hc b h2 (by omega)
  · right
    exact ⟨w, List.mem_singleton.mpr rfl, rfl, by simp only [single, Id.run, pure, hl]; omega⟩

/-- `add` over the natural numbers. It wraps nowhere. -/
theorem add_exact (size : UInt64) (l : Limits) (s : Span) (ws : List Want) (g : Good size l s ws)
    (w : Want) (h : Valid size w) (hs : s.first.toNat ≤ w.offset.toNat) :
    (stop w ≤ s.last.toNat + 1 ∧ add s w l = (s, true)) ∨
    (s.last.toNat + 1 < stop w ∧ ∃ gap : UInt64, gap.toNat = w.offset.toNat - (s.last.toNat + 1) ∧
      ((gap.toNat ≤ l.gap.toNat ∧ s.extra.toNat + gap.toNat ≤ l.extra.toNat ∧
          stop w - s.first.toNat ≤ l.span.toNat ∧
          add s w l = ({ s with last := w.offset + (w.length - 1), extra := s.extra + gap }, true)) ∨
        (¬ (gap.toNat ≤ l.gap.toNat ∧ s.extra.toNat + gap.toNat ≤ l.extra.toNat ∧
          stop w - s.first.toNat ≤ l.span.toNat) ∧ add s w l = (s, false)))) := by
  have hl := last_exact size w h
  have h0 := h.1
  have hst : stop w = w.offset.toNat + w.length.toNat := rfl
  have he := g.extra
  by_cases hc : w.offset + (w.length - 1) ≤ s.last
  · left
    have := UInt64.le_iff_toNat_le.mp hc
    exact ⟨by omega, by simp [add, Id.run, pure, hc]⟩
  · right
    have hc' : ¬ (w.offset + (w.length - 1)).toNat ≤ s.last.toNat := fun x => hc (UInt64.le_iff_toNat_le.mpr x)
    refine ⟨by omega, if w.offset > s.last then w.offset - s.last - 1 else 0, ?_⟩
    have hgap : (if w.offset > s.last then w.offset - s.last - 1 else 0 : UInt64).toNat
        = w.offset.toNat - (s.last.toNat + 1) := by
      split
      · next x =>
        have x' := UInt64.lt_iff_toNat_lt.mp x
        have y : (w.offset - s.last).toNat = w.offset.toNat - s.last.toNat :=
          UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega))
        rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by rw [one, y]; omega)), y, one]; omega
      · next x =>
        have x' : ¬ s.last.toNat < w.offset.toNat := fun y => x (UInt64.lt_iff_toNat_lt.mpr y)
        show 0 = _; omega
    refine ⟨hgap, ?_⟩
    have hrun : add s w l = (if (decide ((if w.offset > s.last then w.offset - s.last - 1 else 0 : UInt64) > l.gap)
          || decide ((if w.offset > s.last then w.offset - s.last - 1 else 0 : UInt64) > l.extra - s.extra)
          || decide (w.offset + (w.length - 1) - s.first ≥ l.span)) then (s, false)
        else ({ s with last := w.offset + (w.length - 1),
                       extra := s.extra + (if w.offset > s.last then w.offset - s.last - 1 else 0) }, true)) := by
      by_cases x : w.offset > s.last <;> simp only [add, Id.run, pure, hc, x, decide_true, decide_false] <;> rfl
    generalize (if w.offset > s.last then w.offset - s.last - 1 else 0 : UInt64) = gap at hgap hrun
    have e1 : (l.extra - s.extra).toNat = l.extra.toNat - s.extra.toNat :=
      UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr he)
    have e2 : (w.offset + (w.length - 1) - s.first).toNat = stop w - 1 - s.first.toNat := by
      rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega)), hl]
    have ho := g.order
    by_cases x : gap.toNat ≤ l.gap.toNat ∧ s.extra.toNat + gap.toNat ≤ l.extra.toNat ∧
        stop w - s.first.toNat ≤ l.span.toNat
    · left
      refine ⟨x.1, x.2.1, x.2.2, ?_⟩
      have a1 : ¬ gap > l.gap := fun y => by have := UInt64.lt_iff_toNat_lt.mp y; omega
      have a2 : ¬ gap > l.extra - s.extra := fun y => by have := UInt64.lt_iff_toNat_lt.mp y; omega
      have a3 : ¬ w.offset + (w.length - 1) - s.first ≥ l.span := fun y => by
        have := UInt64.le_iff_toNat_le.mp y; omega
      rw [hrun]; simp [a1, a2, a3]
    · right
      refine ⟨x, ?_⟩
      rw [hrun, ite_eq_left]
      simp only [Bool.or_eq_true, decide_eq_true_eq]
      by_cases b1 : gap.toNat ≤ l.gap.toNat
      · by_cases b2 : s.extra.toNat + gap.toNat ≤ l.extra.toNat
        · right; apply UInt64.le_iff_toNat_le.mpr; omega
        · left; right; apply UInt64.lt_iff_toNat_lt.mpr; omega
      · left; left; apply UInt64.lt_iff_toNat_lt.mpr; omega

/-- A range that was added keeps everything that was true of the span. The first byte never
changes, so `place` stays right for the ranges added before. -/
theorem add_good (size : UInt64) (l : Limits) (s : Span) (ws : List Want) (g : Good size l s ws)
    (w : Want) (h : Valid size w) (hs : ∀ v ∈ ws, v.offset.toNat ≤ w.offset.toNat)
    (ht : (add s w l).2 = true) : Good size l (add s w l).1 (w :: ws) ∧ (add s w l).1.first = s.first := by
  have hst : stop w = w.offset.toNat + w.length.toNat := rfl
  have h0 := h.1
  have h1 := h.2
  have ho := g.order
  obtain ⟨u, hu⟩ := List.exists_mem_of_ne_nil _ g.some
  have hf : s.first.toNat ≤ w.offset.toNat := Nat.le_trans (g.holds u hu).1 (hs u hu)
  -- Bytes of the old span from the offset of w on are asked for already.
  have old : ∀ b, w.offset.toNat ≤ b → b ≤ s.last.toNat → ∃ v ∈ ws, Covers v b := by
    intro b hb1 hb2
    have top : ∀ k : List Want, k ≠ [] → ∃ v ∈ k, ∀ x ∈ k, x.offset.toNat ≤ v.offset.toNat := by
      intro k
      induction k with
      | nil => intro x; exact absurd rfl x
      | cons a t ih =>
        intro _
        by_cases e : t = []
        · subst e; exact ⟨a, by simp, by simp⟩
        · obtain ⟨v, hv, hm⟩ := ih e
          by_cases c : a.offset.toNat ≤ v.offset.toNat
          · refine ⟨v, List.mem_cons_of_mem _ hv, ?_⟩
            intro x hx
            rcases List.mem_cons.mp hx with e | e
            · rw [e]; exact c
            · exact hm x e
          · refine ⟨a, by simp, ?_⟩
            intro x hx
            rcases List.mem_cons.mp hx with e | e
            · rw [e]; exact Nat.le_refl _
            · have := hm x e; omega
    obtain ⟨v, hv, hm⟩ := top ws g.some
    exact g.top v hv b (Nat.le_trans (hs v hv) hb1) hb2 hm
  have more : ∀ b, (∃ v ∈ ws, Covers v b) → ∃ v ∈ w :: ws, Covers v b :=
    fun b ⟨v, hv, hc⟩ => ⟨v, List.mem_cons_of_mem _ hv, hc⟩
  have valid' : ∀ v ∈ w :: ws, Valid size v := by
    intro v hv
    rcases List.mem_cons.mp hv with e | e
    · rw [e]; exact h
    · exact g.valid v e
  -- Inside the old span the new range asks for nothing new.
  have same : ∀ n, s.first.toNat + n ≤ s.last.toNat + 1 →
      unasked (w :: ws) s.first.toNat n = unasked ws s.first.toNat n := by
    intro n hn
    apply unasked_same
    intro b _ hb
    constructor
    · intro x v hv; exact x v (List.mem_cons_of_mem _ hv)
    · intro x v hv hc
      rcases List.mem_cons.mp hv with e | e
      · rw [e] at hc
        obtain ⟨y, hy, hd⟩ := old b hc.1 (by omega)
        exact x y hy hd
      · exact x v e hc
  rcases add_exact size l s ws g w h hf with ⟨a1, a2⟩ | ⟨a1, gap, a2, ⟨b1, b2, b3, a3⟩ | ⟨_, a3⟩⟩
  · rw [a2]
    refine ⟨⟨by simp, valid', ?_, ho, g.room, ?_, g.extra, ?_, ?_⟩, rfl⟩ <;> dsimp only
    · intro v hv
      rcases List.mem_cons.mp hv with e | e
      · rw [e]; exact ⟨hf, a1⟩
      · exact g.holds v e
    · intro v _ b hb1 hb2 hm
      exact more b (old b (Nat.le_trans (hm w (by simp)) hb1) hb2)
    · rw [same _ (by omega)]; exact g.exact
    · rcases g.span with e | ⟨v, hv, e⟩
      · exact Or.inl e
      · exact Or.inr ⟨v, List.mem_cons_of_mem _ hv, e⟩
  · have hl := last_exact size w h
    have h64 := l.extra.toNat_lt
    have hx : (s.extra + gap).toNat = s.extra.toNat + gap.toNat := by
      rw [UInt64.toNat_add]; exact Nat.mod_eq_of_lt (by omega)
    rw [a3]
    refine ⟨⟨by simp, valid', ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩, rfl⟩ <;> simp only [hl, hx]
    · intro v hv
      rcases List.mem_cons.mp hv with e | e
      · rw [e]; omega
      · have := g.holds v e; omega
    · omega
    · omega
    · intro v _ b hb1 hb2 hm
      exact ⟨w, by simp, Nat.le_trans (hm w (by simp)) hb1, by omega⟩
    · exact b2
    · have e : stop w - 1 + 1 - s.first.toNat =
          (s.last.toNat + 1 - s.first.toNat) + (gap.toNat + (stop w - (s.last.toNat + 1 + gap.toNat))) := by omega
      have e1 : s.first.toNat + (s.last.toNat + 1 - s.first.toNat) = s.last.toNat + 1 := by omega
      rw [e, unasked_split, unasked_split, same _ (by omega), ← g.exact, e1,
        unasked_all (w :: ws) (s.last.toNat + 1) gap.toNat, unasked_zero]
      · omega
      · intro b hb1 hb2; exact ⟨w, by simp, by omega, by omega⟩
      · intro b hb1 hb2 v hv hc
        rcases List.mem_cons.mp hv with e | e
        · rw [e] at hc; have := hc.1; omega
        · have := (g.holds v e).2; have := hc.2; omega
    · left; omega
  · rw [a3] at ht; exact absurd ht (by simp)

/-! ## The whole plan -/

structure Group where
  s : Span
  ws : List Want

/-- The loop of the caller: the newest span and the newest range come first. -/
def step (l : Limits) : List Group → Want → List Group
  | [], w => [⟨single w, [w]⟩]
  | g :: gs, w =>
    if (add g.s w l).2 then ⟨(add g.s w l).1, w :: g.ws⟩ :: gs else ⟨single w, [w]⟩ :: g :: gs

def plan (l : Limits) (ws : List Want) : List Group := ws.foldl (step l) []

def Sorted (ws : List Want) : Prop := ws.Pairwise (fun a b => a.offset.toNat ≤ b.offset.toNat)

/-- Every range is in one span and each span is `Good`; a later span begins no earlier and ends later. -/
structure Whole (size : UInt64) (l : Limits) (ws : List Want) (gs : List Group) : Prop where
  every : gs.flatMap Group.ws = ws.reverse
  good : ∀ g ∈ gs, Good size l g.s g.ws
  order : gs.Pairwise (fun a b => b.s.first.toNat ≤ a.s.first.toNat ∧ b.s.last.toNat < a.s.last.toNat)

theorem step_whole (size : UInt64) (l : Limits) (ws : List Want) (gs : List Group) (w : Want)
    (h : Whole size l ws gs) (hw : Valid size w) (hs : ∀ v ∈ ws, v.offset.toNat ≤ w.offset.toNat) :
    Whole size l (ws ++ [w]) (step l gs w) := by
  obtain ⟨h1, h2, h3⟩ := h
  have hin : ∀ g ∈ gs, ∀ v ∈ g.ws, v.offset.toNat ≤ w.offset.toNat := by
    intro g hg v hv
    apply hs
    rw [← List.mem_reverse, ← h1]
    exact List.mem_flatMap.mpr ⟨g, hg, hv⟩
  have hfirst : ∀ g ∈ gs, g.s.first.toNat ≤ w.offset.toNat := by
    intro g hg
    obtain ⟨u, hu⟩ := List.exists_mem_of_ne_nil _ (h2 g hg).some
    exact Nat.le_trans ((h2 g hg).holds u hu).1 (hin g hg u hu)
  cases gs with
  | nil =>
    refine ⟨by simp [step] at *; simp [h1], ?_, by simp [step]⟩
    intro g hg
    rw [show g = ⟨single w, [w]⟩ from List.mem_singleton.mp hg]
    exact single_good size l w hw
  | cons g gs =>
    have hg := h2 g (by simp)
    have h4 := List.pairwise_cons.mp h3
    by_cases ht : (add g.s w l).2 = true
    · have ha := add_good size l g.s g.ws hg w hw (hin g (by simp)) ht
      have hlast : g.s.last.toNat ≤ (add g.s w l).1.last.toNat := by
        rcases add_exact size l g.s g.ws hg w hw (hfirst g (by simp)) with
          ⟨_, a⟩ | ⟨a1, _, _, ⟨_, _, _, a⟩ | ⟨_, a⟩⟩
        · rw [a]; exact Nat.le_refl _
        · rw [a]; show _ ≤ (w.offset + (w.length - 1)).toNat; rw [last_exact size w hw]; omega
        · rw [a]; exact Nat.le_refl _
      simp only [step, ht, ite_true]
      refine ⟨by simpa using h1, ?_, ?_⟩
      · intro x hx
        rcases List.mem_cons.mp hx with e | e
        · rw [e]; exact ha.1
        · exact h2 x (List.mem_cons_of_mem _ e)
      · refine List.pairwise_cons.mpr ⟨?_, h4.2⟩
        intro x hx
        have := h4.1 x hx
        show _ ≤ (add g.s w l).1.first.toNat ∧ _ < (add g.s w l).1.last.toNat
        rw [ha.2]; exact ⟨this.1, by omega⟩
    · have hnew := single_good size l w hw
      have hlast : g.s.last.toNat < (single w).last.toNat := by
        rcases add_exact size l g.s g.ws hg w hw (hfirst g (by simp)) with
          ⟨_, a⟩ | ⟨a1, _, _, ⟨_, _, _, a⟩ | ⟨_, a⟩⟩
        · rw [a] at ht; exact absurd rfl ht
        · rw [a] at ht; exact absurd rfl ht
        · show _ < (w.offset + (w.length - 1)).toNat; rw [last_exact size w hw]; omega
      simp only [step, ht]
      refine ⟨by simpa using h1, ?_, ?_⟩
      · intro x hx
        rcases List.mem_cons.mp hx with e | e
        · rw [e]; exact hnew
        · exact h2 x e
      · refine List.pairwise_cons.mpr ⟨?_, h3⟩
        intro x hx
        show _ ≤ w.offset.toNat ∧ _ < (single w).last.toNat
        refine ⟨hfirst x hx, ?_⟩
        rcases List.mem_cons.mp hx with e | e
        · rw [e]; exact hlast
        · have := (h4.1 x e).2; omega

theorem plan_whole (size : UInt64) (l : Limits) (ws : List Want) (hv : ∀ w ∈ ws, Valid size w)
    (hs : Sorted ws) : Whole size l ws (plan l ws) := by
  have key : ∀ (rest done : List Want) (gs : List Group), Whole size l done gs →
      (∀ w ∈ rest, Valid size w) → Sorted (done ++ rest) →
      Whole size l (done ++ rest) (rest.foldl (step l) gs) := by
    intro rest
    induction rest with
    | nil => intro done gs h _ _; simpa using h
    | cons w t ih =>
      intro done gs h hv hs
      have hd := (List.pairwise_append.mp hs).2.2
      have e : done ++ w :: t = (done ++ [w]) ++ t := by simp
      rw [e] at hs ⊢
      exact ih _ _ (step_whole size l done gs w h (hv w (by simp)) (fun v x => hd v x w (by simp)))
        (fun v x => hv v (List.mem_cons_of_mem _ x)) hs
  simpa [plan] using key ws [] [] ⟨rfl, by simp, by simp⟩ hv (by simpa using hs)

/-- G1: a range lies whole in the answer for its span, at `place`. -/
theorem place_exact (size : UInt64) (l : Limits) (s : Span) (ws : List Want) (g : Good size l s ws)
    (w : Want) (hw : w ∈ ws) :
    s.first.toNat + (place s w).toNat = w.offset.toNat ∧
      (place s w).toNat + w.length.toNat ≤ (bytes s).toNat ∧
      (bytes s).toNat = s.last.toNat + 1 - s.first.toNat := by
  obtain ⟨h1, h2⟩ := g.holds w hw
  have h3 := g.room
  have h4 := g.order
  have h64 := size.toNat_lt
  have hp : (place s w).toNat = w.offset.toNat - s.first.toNat := by
    simp only [place, Id.run, pure]
    exact UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h1)
  have hb : (bytes s).toNat = s.last.toNat + 1 - s.first.toNat := by
    simp only [bytes, Id.run, pure]
    rw [UInt64.toNat_add, UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h4), one,
      Nat.mod_eq_of_lt (by omega)]; omega
  unfold stop at h2
  omega

/-- G2 and G3 in plain numbers. -/
theorem limits_hold (size : UInt64) (l : Limits) (ws : List Want) (hv : ∀ w ∈ ws, Valid size w)
    (hs : Sorted ws) (g : Group) (hg : g ∈ plan l ws) :
    g.s.last.toNat < size.toNat ∧
    (unasked g.ws g.s.first.toNat (g.s.last.toNat + 1 - g.s.first.toNat) ≤ l.extra.toNat) ∧
    (g.s.last.toNat + 1 - g.s.first.toNat ≤ l.span.toNat ∨
      ∃ w ∈ g.ws, g.s.first.toNat = w.offset.toNat ∧ g.s.last.toNat + 1 = stop w) := by
  have h := (plan_whole size l ws hv hs).good g hg
  exact ⟨h.room, h.exact ▸ h.extra, h.span⟩

/-- `take` never lets the sum pass the limit, and never wraps. -/
theorem take_exact (r : Room) (s : Span) (h : r.used.toNat ≤ r.limit.toNat) :
    if r.used.toNat + (bytes s).toNat ≤ r.limit.toNat
    then (take r s).2 = true ∧ (take r s).1.limit = r.limit ∧
      (take r s).1.used.toNat = r.used.toNat + (bytes s).toNat
    else take r s = (r, false) := by
  have h64 := r.limit.toNat_lt
  have e : (r.limit - r.used).toNat = r.limit.toNat - r.used.toNat :=
    UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h)
  split
  · next x =>
    have c : ¬ bytes s > r.limit - r.used := fun y => by have := UInt64.lt_iff_toNat_lt.mp y; omega
    simp only [take, Id.run, pure, c, decide_false]
    refine ⟨rfl, rfl, ?_⟩
    show (r.used + bytes s).toNat = _
    rw [UInt64.toNat_add]; exact Nat.mod_eq_of_lt (by omega)
  · next x =>
    have c : bytes s > r.limit - r.used := UInt64.lt_iff_toNat_lt.mpr (by omega)
    simp only [take, Id.run, pure, c, decide_true]; rfl

end Spans
