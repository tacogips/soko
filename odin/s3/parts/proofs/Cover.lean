import Parts

/-! Theorems about the extracted `odin/s3/parts`: the pieces of a span, who holds which
piece, and what `complete` means. The lock, the requests and the writes are outside. -/
namespace Parts

/-- What the caller promises about a span. -/
def Valid (s : Span) : Prop :=
  0 < s.length.toNat ∧ 0 < s.size.toNat ∧ s.first.toNat + s.length.toNat ≤ 2 ^ 64

/-- Start and length of piece i over the natural numbers. -/
def start (s : Span) (i : Nat) : Nat := i * s.size.toNat
def len (s : Span) (i : Nat) : Nat := min s.size.toNat (s.length.toNat - start s i)

/-- `count` does not fault and is the rounded up quotient. -/
theorem count_exact (s : Span) (h : Valid s) :
    ∃ n, count s = some n ∧ 0 < n.toNat ∧ (n.toNat - 1) * s.size.toNat < s.length.toNat ∧
      s.length.toNat ≤ n.toNat * s.size.toNat := by
  obtain ⟨hl, hs, _⟩ := h
  have h0 : s.size ≠ 0 := by
    intro e; rw [e] at hs; simp at hs
  have hd := Nat.div_add_mod s.length.toNat s.size.toNat
  have hm := Nat.mod_lt s.length.toNat hs
  have hc : s.size.toNat * (s.length.toNat / s.size.toNat) =
      s.length.toNat / s.size.toNat * s.size.toNat := Nat.mul_comm _ _
  by_cases hr : s.length % s.size = 0
  · refine ⟨s.length / s.size, by simp [count, raven_rem_u64, raven_div_u64, h0, hr], ?_⟩
    have hr' : s.length.toNat % s.size.toNat = 0 := by
      rw [← UInt64.toNat_mod, hr]; rfl
    rw [UInt64.toNat_div]
    have hp : 0 < s.length.toNat / s.size.toNat := by
      rcases Nat.eq_zero_or_pos (s.length.toNat / s.size.toNat) with e | e
      · rw [e] at hd; omega
      · exact e
    refine ⟨hp, ?_, by omega⟩
    rw [Nat.sub_mul]; omega
  · refine ⟨s.length / s.size + 1, by simp [count, raven_rem_u64, raven_div_u64, h0, hr], ?_⟩
    have hr' : s.length.toNat % s.size.toNat ≠ 0 := by
      intro e; apply hr; apply UInt64.toNat_inj.mp; rw [UInt64.toNat_mod, e]; rfl
    have hq : s.length.toNat / s.size.toNat < s.length.toNat := by
      rcases Nat.lt_or_ge 1 s.size.toNat with e | e
      · exact Nat.div_lt_self hl e
      · omega
    have h64 := s.length.toNat_lt
    have hone : (1 : UInt64).toNat = 1 := rfl
    have hn : (s.length / s.size + 1).toNat = s.length.toNat / s.size.toNat + 1 := by
      rw [UInt64.toNat_add, UInt64.toNat_div, hone]
      exact Nat.mod_eq_of_lt (by omega)
    rw [hn]
    refine ⟨Nat.succ_pos _, ?_, ?_⟩
    · rw [Nat.add_sub_cancel]; omega
    · rw [Nat.succ_mul]; omega

/-- P1: piece i lies at its place in the object and in the file, without a wrap. -/
theorem part_exact (s : Span) (h : Valid s) (i : UInt64) (hi : start s i.toNat < s.length.toNat) :
    (part s i).offset.toNat = start s i.toNat ∧ (part s i).length.toNat = len s i.toNat ∧
      (part s i).first.toNat = s.first.toNat + start s i.toNat ∧
      (part s i).last.toNat = s.first.toNat + start s i.toNat + len s i.toNat - 1 ∧
      0 < len s i.toNat ∧ len s i.toNat ≤ s.size.toNat ∧
      start s i.toNat + len s i.toNat ≤ s.length.toNat := by
  obtain ⟨hl, hs, hf⟩ := h
  have h64 := s.length.toNat_lt
  have ho : (i * s.size).toNat = start s i.toNat := by
    rw [UInt64.toNat_mul]; exact Nat.mod_eq_of_lt (by unfold start at hi; omega)
  have hr : (s.length - i * s.size).toNat = s.length.toNat - start s i.toNat := by
    rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega)), ho]
  have hone : (1 : UInt64).toNat = 1 := rfl
  have hfirst : (s.first + i * s.size).toNat = s.first.toNat + start s i.toNat := by
    rw [UInt64.toNat_add, ho]; exact Nat.mod_eq_of_lt (by omega)
  have key : ∀ l : UInt64, l.toNat = len s i.toNat →
      (s.first + i * s.size + (l - 1)).toNat = s.first.toNat + start s i.toNat + len s i.toNat - 1 := by
    intro l e
    have hp : 0 < len s i.toNat := by unfold len; omega
    have hq : start s i.toNat + len s i.toNat ≤ s.length.toNat := by unfold len; omega
    rw [UInt64.toNat_add, hfirst,
      UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega)), hone, e]
    rw [Nat.mod_eq_of_lt (by omega)]; omega
  have hlen : 0 < len s i.toNat ∧ len s i.toNat ≤ s.size.toNat ∧
      start s i.toNat + len s i.toNat ≤ s.length.toNat := by unfold len; omega
  by_cases hc : s.length - i * s.size > s.size
  · have hc' : s.size.toNat < s.length.toNat - start s i.toNat := by
      have := UInt64.lt_iff_toNat_lt.mp hc; omega
    have e : s.size.toNat = len s i.toNat := by unfold len; omega
    simp only [part, Id.run, pure, hc, decide_true, ite_true]
    exact ⟨ho, e, hfirst, key _ e, hlen⟩
  · have hc' : ¬ s.size.toNat < s.length.toNat - start s i.toNat := by
      intro x; exact hc (UInt64.lt_iff_toNat_lt.mpr (by omega))
    have e : (s.length - i * s.size).toNat = len s i.toNat := by unfold len; omega
    simp only [part, Id.run, pure, hc, decide_false]
    exact ⟨ho, e, hfirst, key _ e, hlen⟩

/-- P1: every byte of the span lies in exactly one piece. -/
theorem one_part (s : Span) (h : Valid s) (b : Nat) (hb : b < s.length.toNat) :
    ∃ i, (start s i ≤ b ∧ b < start s i + len s i) ∧
      ∀ j, start s j ≤ b ∧ b < start s j + len s j → j = i := by
  obtain ⟨_, hs, _⟩ := h
  have hd := Nat.div_add_mod b s.size.toNat
  have hm := Nat.mod_lt b hs
  have hc : s.size.toNat * (b / s.size.toNat) = b / s.size.toNat * s.size.toNat := Nat.mul_comm _ _
  refine ⟨b / s.size.toNat, ⟨by unfold start; omega, by unfold len start; omega⟩, ?_⟩
  intro j ⟨h1, h2⟩
  have h3 : b < j * s.size.toNat + s.size.toNat := by unfold len start at h2; omega
  symm
  apply Nat.div_eq_of_lt_le
  · unfold start at h1; omega
  · rw [Nat.succ_mul]; exact h3

/-! ## Who holds which piece -/

/-- The counters together with the pieces they stand for. -/
structure Group where
  s : State
  held : List Nat -- claimed, being written
  done : List Nat
  lost : List Nat -- given up

/-- One call of `advance` by a caller that finishes and fails only pieces it holds. -/
inductive Step (span : Span) (n : UInt64) : Group → Group → Prop
  | claim (g : Group) (h : (advance g.s n Event.Claim 0).2 = true) :
      Step span n g { g with s := (advance g.s n Event.Claim 0).1, held := g.s.next.toNat :: g.held }
  | refused (g : Group) (h : (advance g.s n Event.Claim 0).2 = false) :
      Step span n g { g with s := (advance g.s n Event.Claim 0).1 }
  | finish (g : Group) (p : UInt64) (h : p.toNat ∈ g.held) :
      Step span n g { g with
        s := (advance g.s n Event.Finish (part span p).length).1
        held := g.held.erase p.toNat, done := p.toNat :: g.done }
  | fail (g : Group) (p : Nat) (h : p ∈ g.held) :
      Step span n g { g with
        s := (advance g.s n Event.Fail 0).1, held := g.held.erase p, lost := p :: g.lost }
  | stop (g : Group) : Step span n g { g with s := (advance g.s n Event.Stop 0).1 }

inductive Reach (span : Span) (n : UInt64) : Group → Prop
  | init : Reach span n ⟨⟨0, 0, 0, 0, false⟩, [], [], []⟩
  | step (g g' : Group) (h : Reach span n g) (hs : Step span n g g') : Reach span n g'

def total (s : Span) (l : List Nat) : Nat := (l.map (len s)).sum

theorem total_perm (s : Span) {a b : List Nat} (h : a.Perm b) : total s a = total s b :=
  (h.map (len s)).sum_nat

theorem total_append (s : Span) (a b : List Nat) : total s (a ++ b) = total s a + total s b := by
  simp [total]

/-- The first k pieces hold the first k * size bytes, up to the end of the span. -/
theorem total_range (s : Span) (k : Nat) :
    total s (List.range k) = min (start s k) s.length.toNat := by
  induction k with
  | zero => simp [total, start]
  | succ k ih =>
    rw [List.range_succ, total_append, ih]
    have : start s (k + 1) = start s k + s.size.toNat := by unfold start; rw [Nat.succ_mul]
    simp only [total, List.map_cons, List.map_nil, List.sum_cons, List.sum_nil, len]
    omega

structure Good (span : Span) (n : UInt64) (g : Group) : Prop where
  places : (g.held ++ (g.done ++ g.lost)).Perm (List.range g.s.next.toNat)
  bound : g.s.next.toNat ≤ n.toNat
  running : g.s.running.toNat = g.held.length
  finished : g.s.finished.toNat = g.done.length
  received : g.s.received.toNat = total span g.done
  whole : g.s.stopped = false → g.lost = []

theorem erase_front {l : List Nat} {p : Nat} (h : p ∈ l) (r : List Nat) :
    (l.erase p ++ p :: r).Perm (l ++ r) :=
  List.perm_middle.trans ((List.perm_cons_erase h).symm.append_right r)

theorem good_step (span : Span) (hv : Valid span) (n : UInt64) (hn : count span = some n)
    (g g' : Group) (hg : Good span n g) (hs : Step span n g g') : Good span n g' := by
  obtain ⟨m, hm, _, hlow, _⟩ := count_exact span hv
  have hmn : m = n := Option.some.inj (hm.symm.trans hn)
  subst hmn
  have hone : (1 : UInt64).toNat = 1 := rfl
  have hl := hg.places.length_eq
  simp only [List.length_append, List.length_range] at hl
  have h64 := m.toNat_lt
  have hb := hg.bound
  have hr := hg.running
  have hf := hg.finished
  cases hs with
  | claim h =>
    have hc : (g.s.stopped || decide (g.s.next ≥ m)) = false := by
      cases e : (g.s.stopped || decide (g.s.next ≥ m)) with
      | false => rfl
      | true => simp [advance, Id.run, pure, e] at h
    have hlt : g.s.next.toNat < m.toNat := by
      simp only [Bool.or_eq_false_iff, decide_eq_false_iff_not] at hc
      exact Nat.lt_of_not_le fun x => hc.2 (UInt64.le_iff_toNat_le.mpr x)
    have hnext : (g.s.next + 1).toNat = g.s.next.toNat + 1 := by rw [UInt64.toNat_add]; omega
    simp only [advance, Id.run, pure, hc]
    refine ⟨?_, ?_, ?_, hf, hg.received, hg.whole⟩
    · show (g.s.next.toNat :: (g.held ++ (g.done ++ g.lost))).Perm (List.range (g.s.next + 1).toNat)
      rw [hnext, List.range_succ]
      exact (hg.places.cons _).trans (List.perm_append_singleton _ _).symm
    · show (g.s.next + 1).toNat ≤ _; omega
    · show (g.s.running + 1).toNat = _
      rw [UInt64.toNat_add, List.length_cons]; omega
  | refused h =>
    have hc : (g.s.stopped || decide (g.s.next ≥ m)) = true := by
      cases e : (g.s.stopped || decide (g.s.next ≥ m)) with
      | true => rfl
      | false => simp [advance, Id.run, pure, e] at h
    simp only [advance, Id.run, pure, hc]
    exact hg
  | finish p h =>
    have hpos := List.length_pos_of_mem h
    have hmem : p.toNat < g.s.next.toNat :=
      List.mem_range.mp (hg.places.mem_iff.mp (List.mem_append_left _ h))
    have hin : start span p.toNat < span.length.toNat := by
      have : p.toNat * span.size.toNat ≤ (m.toNat - 1) * span.size.toNat :=
        Nat.mul_le_mul_right _ (by omega)
      unfold start; omega
    have hlen := (part_exact span hv p hin).2.1
    have hp : (g.held.erase p.toNat ++ (p.toNat :: g.done ++ g.lost)).Perm
        (List.range g.s.next.toNat) := (erase_front h _).trans hg.places
    have hsum := total_perm span hp
    rw [total_range, total_append, total_append] at hsum
    have hcons : total span (p.toNat :: g.done) = len span p.toNat + total span g.done := by
      simp [total]
    have hs64 := span.length.toNat_lt
    simp only [advance, Id.run, pure]
    refine ⟨hp, hb, ?_, ?_, ?_, hg.whole⟩
    · show (g.s.running - 1).toNat = _
      rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega)),
        List.length_erase_of_mem h]; omega
    · show (g.s.finished + 1).toNat = _
      rw [UInt64.toNat_add, List.length_cons]; omega
    · show (g.s.received + (part span p).length).toNat = _
      rw [UInt64.toNat_add, hlen, hg.received, hcons]; omega
  | fail p h =>
    have hpos := List.length_pos_of_mem h
    have hp : (g.held.erase p ++ (g.done ++ p :: g.lost)).Perm (List.range g.s.next.toNat) := by
      refine List.Perm.trans ?_ ((erase_front h (g.done ++ g.lost)).trans hg.places)
      exact List.perm_middle.append_left _
    have hrun : (g.s.running - 1).toNat = (g.held.erase p).length := by
      rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega)),
        List.length_erase_of_mem h]; omega
    cases e : g.s.stopped <;> simp only [advance, Id.run, pure, e] <;>
      exact ⟨hp, hb, hrun, hf, hg.received, fun x => by simp_all⟩
  | stop =>
    cases e : g.s.stopped <;> simp only [advance, Id.run, pure, e]
    · exact ⟨hg.places, hb, hr, hf, hg.received, fun x => by simp_all⟩
    · exact ⟨hg.places, hb, hr, hf, hg.received, fun x => by simp_all⟩

theorem reach_good (span : Span) (hv : Valid span) (n : UInt64) (hn : count span = some n)
    (g : Group) (h : Reach span n g) : Good span n g := by
  induction h with
  | init => exact ⟨by simp, by simp, rfl, rfl, rfl, fun _ => rfl⟩
  | step a b _ hs ih => exact good_step span hv n hn a b ih hs

/-- P2: a claim gives a piece that nobody holds, finished or gave up, and that exists. -/
theorem claim_fresh (span : Span) (hv : Valid span) (n : UInt64) (hn : count span = some n)
    (g : Group) (h : Reach span n g) (hc : (advance g.s n Event.Claim 0).2 = true) :
    g.s.next.toNat < n.toNat ∧ g.s.next.toNat ∉ g.held ∧ g.s.next.toNat ∉ g.done ∧
      g.s.next.toNat ∉ g.lost := by
  have hg := reach_good span hv n hn g h
  have hlt : g.s.next.toNat < n.toNat := by
    cases e : (g.s.stopped || decide (g.s.next ≥ n)) with
    | true => simp [advance, Id.run, pure, e] at hc
    | false =>
      simp only [Bool.or_eq_false_iff, decide_eq_false_iff_not] at e
      exact Nat.lt_of_not_le fun x => e.2 (UInt64.le_iff_toNat_le.mpr x)
  have hno : g.s.next.toNat ∉ g.held ++ (g.done ++ g.lost) := fun x =>
    Nat.lt_irrefl _ (List.mem_range.mp (hg.places.mem_iff.mp x))
  simp only [List.mem_append, not_or] at hno
  exact ⟨hlt, hno⟩

/-- P2: the pieces that are held, finished and given up are all different. -/
theorem one_owner (span : Span) (hv : Valid span) (n : UInt64) (hn : count span = some n)
    (g : Group) (h : Reach span n g) : (g.held ++ (g.done ++ g.lost)).Nodup :=
  (reach_good span hv n hn g h).places.nodup_iff.mpr List.nodup_range

/-- P3: `complete` says exactly that every piece is finished, none is held or given up and the
download was not stopped. In particular the byte count never refuses a complete file. -/
theorem complete_iff (span : Span) (hv : Valid span) (n : UInt64) (hn : count span = some n)
    (g : Group) (h : Reach span n g) :
    complete g.s span = some true ↔
      g.s.stopped = false ∧ g.held = [] ∧ g.done.Perm (List.range n.toNat) := by
  have hg := reach_good span hv n hn g h
  obtain ⟨m, hm, _, _, hup⟩ := count_exact span hv
  have hmn : m = n := Option.some.inj (hm.symm.trans hn)
  subst hmn
  have hform : complete g.s span = some true ↔
      g.s.stopped = false ∧ g.s.running = 0 ∧ g.s.finished = m ∧ g.s.received = span.length := by
    unfold complete
    cases g.s.stopped <;> by_cases h1 : g.s.running = 0 <;> simp [h1, hn]
  rw [hform]
  constructor
  · intro ⟨h1, h2, h3, _⟩
    have hh : g.held = [] := by
      apply List.eq_nil_of_length_eq_zero
      rw [← hg.running, h2]; rfl
    have hp := hg.places
    rw [hh, hg.whole h1, List.append_nil, List.nil_append] at hp
    have hl := hp.length_eq
    rw [List.length_range, ← hg.finished, h3] at hl
    rw [← hl] at hp
    exact ⟨h1, hh, hp⟩
  · intro ⟨h1, h2, h3⟩
    refine ⟨h1, ?_, ?_, ?_⟩
    · apply UInt64.toNat_inj.mp; rw [hg.running, h2]; rfl
    · apply UInt64.toNat_inj.mp; rw [hg.finished, h3.length_eq, List.length_range]
    · apply UInt64.toNat_inj.mp
      rw [hg.received, total_perm span h3, total_range]
      unfold start; omega

/-- P4: once stopped, no claim succeeds, nothing starts it again, and no later event is the
first cause. -/
theorem stopped_stays (s : State) (n b : UInt64) (e : Event) (h : s.stopped = true) :
    (advance s n e b).1.stopped = true ∧ (advance s n e b).1.next = s.next ∧
      ((advance s n e b).2 = true → e = Event.Finish) := by
  cases e <;> simp [advance, Id.run, pure, h]

/-- P4: the first Fail or Stop is the one whose cause is reported. -/
theorem first_cause (s : State) (n b : UInt64) (e : Event) (he : e = Event.Fail ∨ e = Event.Stop) :
    (advance s n e b).1.stopped = true ∧ ((advance s n e b).2 = true ↔ s.stopped = false) := by
  rcases he with rfl | rfl <;> cases h : s.stopped <;> simp [advance, Id.run, pure, h]

end Parts
