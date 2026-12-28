import Pages

/-! Theorems about the extracted `odin/s3/pages`: the counters and the decision of a paged
listing. The caller compares the tokens and sends the requests; that is outside. -/
namespace Pages

/-- No counter is over its limit. -/
def Within (l : Limits) (c : Counts) : Prop :=
  c.pages.toNat ≤ l.pages.toNat ∧ c.entries.toNat ≤ l.entries.toNat ∧
    c.bytes.toNat ≤ l.bytes.toNat ∧ c.tokens.toNat ≤ l.tokens.toNat

theorem fits_iff (limit used cost : UInt64) :
    fits limit used cost = true ↔ used.toNat + cost.toNat ≤ limit.toNat := by
  simp only [fits, Id.run, pure, Bool.and_eq_true, decide_eq_true_eq, UInt64.le_iff_toNat_le]
  constructor
  · intro ⟨h1, h2⟩
    rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h1)] at h2
    omega
  · intro h
    have h1 : used.toNat ≤ limit.toNat := by omega
    refine ⟨h1, ?_⟩
    rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr h1)]
    omega

theorem may_ask_iff (l : Limits) (c : Counts) :
    may_ask l c = true ↔ c.pages.toNat < l.pages.toNat := by
  simp [may_ask, Id.run, pure, UInt64.lt_iff_toNat_lt]

theorem add_exact (limit used cost : UInt64) (h : used.toNat + cost.toNat ≤ limit.toNat) :
    (used + cost).toNat = used.toNat + cost.toNat := by
  have := limit.toNat_lt
  rw [UInt64.toNat_add]
  omega

/-- The page itself can be paid for. -/
def Affordable (l : Limits) (c : Counts) (p : Page) : Prop :=
  c.pages.toNat < l.pages.toNat ∧ c.entries.toNat + p.entries.toNat ≤ l.entries.toNat ∧
    c.bytes.toNat + p.bytes.toNat ≤ l.bytes.toNat

/-- The counters after one page, as they are stored. -/
def charge (c : Counts) (p : Page) : Counts :=
  { c with pages := c.pages + 1, entries := c.entries + p.entries, bytes := c.bytes + p.bytes }

theorem charge_exact (l : Limits) (c : Counts) (p : Page) (h : Affordable l c p) :
    (charge c p).pages.toNat = c.pages.toNat + 1 ∧
      (charge c p).entries.toNat = c.entries.toNat + p.entries.toNat ∧
      (charge c p).bytes.toNat = c.bytes.toNat + p.bytes.toNat := by
  obtain ⟨h1, h2, h3⟩ := h
  exact ⟨add_exact l.pages c.pages 1 h1, add_exact _ _ _ h2, add_exact _ _ _ h3⟩

/-- A page over a budget costs nothing. -/
theorem over_budget (l : Limits) (c : Counts) (p : Page) (h : ¬ Affordable l c p) :
    accept c l p = (c, Verdict.Budget) := by
  unfold accept
  cases h1 : may_ask l c with
  | false => simp [Id.run, pure, h1]
  | true =>
    cases h2 : fits l.entries c.entries p.entries with
    | false => simp [Id.run, pure, h1, h2]
    | true =>
      cases h3 : fits l.bytes c.bytes p.bytes with
      | false => simp [Id.run, pure, h1, h2, h3]
      | true =>
        exact absurd ⟨(may_ask_iff _ _).mp h1, (fits_iff _ _ _).mp h2, (fits_iff _ _ _).mp h3⟩ h

/-- The verdict on a page that can be paid for, in the order of the checks. -/
theorem accept_exact (l : Limits) (c : Counts) (p : Page) (h : Affordable l c p) :
    accept c l p =
      if p.truncated = false then (charge c p, Verdict.Done)
      else if p.token = 0 then (charge c p, Verdict.Missing_Token)
      else if p.repeated = true then (charge c p, Verdict.Cycle)
      else if c.pages.toNat + 1 < l.pages.toNat ∧ c.tokens.toNat + p.token.toNat ≤ l.tokens.toNat then
        ({ charge c p with tokens := c.tokens + p.token }, Verdict.Next)
      else (charge c p, Verdict.Budget) := by
  have hc := charge_exact l c p h
  have h1 := (may_ask_iff l c).mpr h.1
  have h2 := (fits_iff _ _ _).mpr h.2.1
  have h3 := (fits_iff _ _ _).mpr h.2.2
  have h4 : may_ask l (charge c p) = true ↔ c.pages.toNat + 1 < l.pages.toNat := by
    rw [may_ask_iff, hc.1]
  have h5 := fits_iff l.tokens c.tokens p.token
  have hu : accept c l p =
      if p.truncated = false then (charge c p, Verdict.Done)
      else if p.token = 0 then (charge c p, Verdict.Missing_Token)
      else if p.repeated = true then (charge c p, Verdict.Cycle)
      else if may_ask l (charge c p) = false then (charge c p, Verdict.Budget)
      else if fits l.tokens c.tokens p.token = false then (charge c p, Verdict.Budget)
      else ({ charge c p with tokens := c.tokens + p.token }, Verdict.Next) := by
    unfold accept charge
    simp only [Id.run, pure, h1, h2, h3]
    cases p.truncated <;> cases p.repeated <;> simp <;> rfl
  rw [hu]
  simp only [← h4, ← h5]
  cases may_ask l (charge c p) <;> cases fits l.tokens c.tokens p.token <;> simp

/-- W3: every step keeps every counter within its limit, whatever the server sends. -/
theorem accept_within (l : Limits) (c : Counts) (p : Page) (h : Within l c) :
    Within l (accept c l p).1 := by
  by_cases ha : Affordable l c p
  · have hc := charge_exact l c p ha
    have hw : Within l (charge c p) := ⟨by have := ha.1; omega, by have := ha.2.1; omega,
      by have := ha.2.2; omega, h.2.2.2⟩
    rw [accept_exact l c p ha]
    split
    · exact hw
    · split
      · exact hw
      · split
        · exact hw
        · split
          · rename_i hn
            exact ⟨hw.1, hw.2.1, hw.2.2.1, by
              show (c.tokens + p.token).toNat ≤ _
              rw [add_exact _ _ _ hn.2]; exact hn.2⟩
          · exact hw
  · rw [over_budget l c p ha]; exact h

/-- W1: `Done` says exactly that the page fits and is the last one. -/
theorem done_iff (l : Limits) (c : Counts) (p : Page) :
    (accept c l p).2 = Verdict.Done ↔ Affordable l c p ∧ p.truncated = false := by
  by_cases ha : Affordable l c p
  · rw [accept_exact l c p ha]
    cases p.truncated <;> simp [ha]
    repeat' split
    all_goals simp
  · rw [over_budget l c p ha]; simp [ha]

/-- W2: the walk goes on only with a token that is present and new, and with a page left. -/
theorem next_iff (l : Limits) (c : Counts) (p : Page) :
    (accept c l p).2 = Verdict.Next ↔ Affordable l c p ∧ p.truncated = true ∧ p.token ≠ 0 ∧
      p.repeated = false ∧ c.pages.toNat + 1 < l.pages.toNat ∧
      c.tokens.toNat + p.token.toNat ≤ l.tokens.toNat := by
  by_cases ha : Affordable l c p
  · rw [accept_exact l c p ha]
    cases p.truncated <;> cases p.repeated <;> by_cases h0 : p.token = 0 <;> simp [ha, h0]
    split <;> simp_all
  · rw [over_budget l c p ha]; simp [ha]

/-- An answer that is no larger than `room` never breaks the byte budget. -/
theorem room_fits (l : Limits) (c : Counts) (n : UInt64) (hc : c.bytes.toNat ≤ l.bytes.toNat)
    (h : n.toNat ≤ (room l c).toNat) :
    fits l.bytes c.bytes n = true ∧ n.toNat ≤ l.response.toNat := by
  rw [fits_iff]
  by_cases h1 : c.bytes ≥ l.bytes
  · have hr : room l c = 0 := by simp [room, Id.run, pure, h1]
    rw [hr] at h
    have : (0 : UInt64).toNat = 0 := rfl
    omega
  · have hs := UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr hc)
    by_cases h2 : l.bytes - c.bytes < l.response
    · have hr : room l c = l.bytes - c.bytes := by simp [room, Id.run, pure, h1, h2]
      rw [hr] at h
      have := UInt64.lt_iff_toNat_lt.mp h2
      omega
    · have hr : room l c = l.response := by simp [room, Id.run, pure, h1, h2]
      rw [hr] at h
      have : ¬ (l.bytes - c.bytes).toNat < l.response.toNat := fun x => h2 (UInt64.lt_iff_toNat_lt.mpr x)
      omega

/-- The walk over the answers of a server: go on after `Next` only. -/
def walk (l : Limits) : Counts → List Page → Counts × Verdict
  | c, [] => (c, Verdict.Next)
  | c, p :: ps => match accept c l p with
    | (c', Verdict.Next) => walk l c' ps
    | r => r

def entriesOf (ps : List Page) : Nat := (ps.map (·.entries.toNat)).sum

/-- W3 for the whole walk. -/
theorem walk_within (l : Limits) (ps : List Page) (c : Counts) (h : Within l c) :
    Within l (walk l c ps).1 := by
  induction ps generalizing c with
  | nil => exact h
  | cons p ps ih =>
    have hs := accept_within l c p h
    unfold walk
    split
    · rename_i c' he; rw [he] at hs; exact ih c' hs
    · exact hs

/-- W1 for the whole walk: a complete listing consists of truncated pages and one last page that
is not truncated. The counters hold exactly these pages and their entries. -/
theorem walk_done (l : Limits) (ps : List Page) (c : Counts)
    (hd : (walk l c ps).2 = Verdict.Done) :
    ∃ first last rest, ps = first ++ last :: rest ∧ (∀ p ∈ first, p.truncated = true) ∧
      last.truncated = false ∧
      (walk l c ps).1.pages.toNat = c.pages.toNat + first.length + 1 ∧
      (walk l c ps).1.entries.toNat = c.entries.toNat + entriesOf first + last.entries.toNat := by
  induction ps generalizing c with
  | nil => simp [walk] at hd
  | cons p ps ih =>
    by_cases hn : (accept c l p).2 = Verdict.Next
    · have hw : walk l c (p :: ps) = walk l (accept c l p).1 ps := by
        rw [walk]
        split
        · rename_i c' he; rw [he]
        · rename_i hr; exact (hr (accept c l p).1 (Prod.ext rfl hn)).elim
      rw [hw] at hd ⊢
      obtain ⟨first, last, rest, h1, h2, h3, h4, h5⟩ := ih _ hd
      obtain ⟨ha, ht, h0, hr, hq⟩ := (next_iff l c p).mp hn
      have hc := charge_exact l c p ha
      have he : (accept c l p).1 = { charge c p with tokens := c.tokens + p.token } := by
        rw [accept_exact l c p ha]; simp [ht, h0, hr, hq]
      rw [he] at h4 h5 ⊢
      refine ⟨p :: first, last, rest, by simp [h1], ?_, h3, ?_, ?_⟩
      · intro q hq'
        rcases List.mem_cons.mp hq' with rfl | hq'
        · exact ht
        · exact h2 q hq'
      · rw [h4]; simp only [List.length_cons]
        have := hc.1; omega
      · rw [h5]; simp only [entriesOf, List.map_cons, List.sum_cons]
        have := hc.2.1; omega
    · have hw : walk l c (p :: ps) = accept c l p := by
        rw [walk]
        split
        · rename_i c' he; exact absurd (by rw [he]) hn
        · rfl
      rw [hw] at hd ⊢
      obtain ⟨ha, ht⟩ := (done_iff l c p).mp hd
      have hc := charge_exact l c p ha
      have he : (accept c l p).1 = charge c p := by rw [accept_exact l c p ha]; simp [ht]
      rw [he]
      exact ⟨[], p, ps, rfl, by simp, ht, by simpa using hc.1, by simpa [entriesOf] using hc.2.1⟩

end Pages
