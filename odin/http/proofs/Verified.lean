/-
Standalone proofs for the pure arithmetic in `numeric.odin`. No runtime linkage,
no `sorry`, no added axioms. `M` stands for the u64 maximum (2^64 - 1); the
theorems hold for any bound, so they hold for that instance.

Scope: arithmetic only. These do not cover TLS, OS timing, file behaviour or
the byte-level state machine.
-/

namespace Http

/-- Odin `checked_step`: accept iff `acc <= (M - d) / b`. -/
def step (M b a d : Nat) : Option Nat :=
  if a ≤ (M - d) / b then some (a * b + d) else none

/-- The overflow test is exactly "the next value fits". -/
theorem fits_iff (M a b d : Nat) (hb : 0 < b) (hd : d ≤ M) :
    a ≤ (M - d) / b ↔ a * b + d ≤ M := by
  rw [Nat.le_div_iff_mul_le hb]
  generalize a * b = m
  omega

theorem step_some (M a b d v : Nat) (hb : 0 < b) (hd : d ≤ M)
    (h : step M b a d = some v) : v = a * b + d ∧ v ≤ M := by
  unfold step at h
  split at h
  · rename_i hle
    have h1 := (fits_iff M a b d hb hd).mp hle
    have h2 : a * b + d = v := Option.some.inj h
    exact ⟨h2.symm, by omega⟩
  · exact absurd h (by simp)

theorem step_none (M a b d : Nat) (hb : 0 < b) (hd : d ≤ M)
    (h : step M b a d = none) : M < a * b + d := by
  unfold step at h
  split at h
  · exact absurd h (by simp)
  · rename_i hn
    have : ¬ a * b + d ≤ M := fun hle => hn ((fits_iff M a b d hb hd).mpr hle)
    omega

/-- Digit loop of `parse_u64` over already-validated digit values. -/
def parseAux (M b : Nat) : Nat → List Nat → Option Nat
  | a, [] => some a
  | a, d :: ds =>
    match step M b a d with
    | some a' => parseAux M b a' ds
    | none => none

/-- Exact (unbounded) value of the digit string. -/
def exact (b : Nat) : Nat → List Nat → Nat
  | a, [] => a
  | a, d :: ds => exact b (a * b + d) ds

theorem le_mul_pos (a b : Nat) (hb : 0 < b) : a ≤ a * b := by
  cases b with
  | zero => exact absurd hb (by decide)
  | succ c => rw [Nat.mul_succ]; omega

theorem exact_ge (b : Nat) (hb : 0 < b) (ds : List Nat) :
    ∀ a, a ≤ exact b a ds := by
  induction ds with
  | nil => intro a; exact Nat.le_refl a
  | cons d ds ih =>
    intro a
    have h1 := ih (a * b + d)
    have h2 := le_mul_pos a b hb
    simp only [exact]
    omega

/-- Accepted result is exactly the mathematical value and fits. -/
theorem parse_some (M b : Nat) (hb : 0 < b) (ds : List Nat) (hds : ∀ d ∈ ds, d ≤ M) :
    ∀ a v, a ≤ M → parseAux M b a ds = some v → v = exact b a ds ∧ v ≤ M := by
  induction ds with
  | nil =>
    intro a v ha h
    simp only [parseAux] at h
    have : a = v := Option.some.inj h
    subst this
    exact ⟨rfl, ha⟩
  | cons d ds ih =>
    intro a v ha h
    simp only [parseAux] at h
    have hd : d ≤ M := hds d (List.mem_cons_self ..)
    have hds' : ∀ x ∈ ds, x ≤ M := fun x hx => hds x (List.mem_cons_of_mem _ hx)
    cases hs : step M b a d with
    | none => rw [hs] at h; exact absurd h (by simp)
    | some a' =>
      rw [hs] at h
      have ⟨e, hle⟩ := step_some M a b d a' hb hd hs
      have := ih hds' a' v hle h
      simp only [exact]
      rw [← e]
      exact this

/-- Rejection means the exact value exceeds the bound (no silent wrap). -/
theorem parse_none (M b : Nat) (hb : 0 < b) (ds : List Nat) (hds : ∀ d ∈ ds, d ≤ M) :
    ∀ a, a ≤ M → parseAux M b a ds = none → M < exact b a ds := by
  induction ds with
  | nil =>
    intro a ha h
    simp only [parseAux] at h
    exact absurd h (by simp)
  | cons d ds ih =>
    intro a ha h
    simp only [parseAux] at h
    have hd : d ≤ M := hds d (List.mem_cons_self ..)
    have hds' : ∀ x ∈ ds, x ≤ M := fun x hx => hds x (List.mem_cons_of_mem _ hx)
    cases hs : step M b a d with
    | none =>
      have h1 := step_none M a b d hb hd hs
      have h2 := exact_ge b hb ds (a * b + d)
      simp only [exact]
      omega
    | some a' =>
      rw [hs] at h
      have ⟨e, hle⟩ := step_some M a b d a' hb hd hs
      have := ih hds' a' hle h
      simp only [exact]
      rw [← e]
      exact this

/-- Odin `consume`: `committed + n <= limit`, tested as `n <= limit - committed`. -/
def consume (limit committed n : Nat) : Option Nat :=
  if n ≤ limit - committed then some (committed + n) else none

theorem consume_some (limit c n r : Nat) (hc : c ≤ limit)
    (h : consume limit c n = some r) : r = c + n ∧ r ≤ limit := by
  unfold consume at h
  split at h
  · rename_i hle
    have : c + n = r := Option.some.inj h
    exact ⟨this.symm, by omega⟩
  · exact absurd h (by simp)

/-- Consuming a sequence of partition sizes. -/
def consumeAll (limit : Nat) : Nat → List Nat → Option Nat
  | c, [] => some c
  | c, n :: ns =>
    match consume limit c n with
    | some c' => consumeAll limit c' ns
    | none => none

/-- Any partition of an accepted length yields the same total, within the cap. -/
theorem consumeAll_some (limit : Nat) (ns : List Nat) :
    ∀ c t, c ≤ limit → consumeAll limit c ns = some t → t = c + ns.sum ∧ t ≤ limit := by
  induction ns with
  | nil =>
    intro c t hc h
    simp only [consumeAll] at h
    have : c = t := Option.some.inj h
    subst this
    simp
    exact hc
  | cons n ns ih =>
    intro c t hc h
    simp only [consumeAll] at h
    cases hs : consume limit c n with
    | none => rw [hs] at h; exact absurd h (by simp)
    | some c' =>
      rw [hs] at h
      have ⟨e, hle⟩ := consume_some limit c n c' hc hs
      have ⟨e2, hle2⟩ := ih c' t hle h
      refine ⟨?_, hle2⟩
      rw [e2, e, List.sum_cons]
      omega

/-- Two partitions of the same total give the same remainder `declared - committed`. -/
theorem partition_same_total (limit : Nat) (xs ys : List Nat) (tx ty : Nat)
    (hsum : xs.sum = ys.sum)
    (hx : consumeAll limit 0 xs = some tx) (hy : consumeAll limit 0 ys = some ty) :
    tx = ty := by
  have h1 := consumeAll_some limit xs 0 tx (Nat.zero_le _) hx
  have h2 := consumeAll_some limit ys 0 ty (Nat.zero_le _) hy
  omega

/-- Rejected consumption never advances past the cap. -/
theorem consume_none (limit c n : Nat) (hc : c ≤ limit)
    (h : consume limit c n = none) : limit < c + n := by
  unfold consume at h
  split at h
  · exact absurd h (by simp)
  · rename_i hn
    omega

end Http
